"""Web API for the AI song generator (Azure Functions, Python, Flex Consumption).

POST /api/songs              start a song  -> {"id": "..."}                       (invite code required)
GET  /api/songs/{id}         poll          -> {"state": "queued|running|done|failed", ...}
GET  /api/songs/{id}/audio   MP3 stream (the 32-hex id is the secret that identifies the song)

The browser (GitHub Pages) never talks to Azure directly: this app uses its managed identity to
  * call Azure OpenAI (lyrics), * start the GPU Container Apps job, * read the finished MP3 from the private storage account.
"""
import base64
import datetime
import hashlib
import hmac
import json
import logging
import os
import random
import re
import time
import urllib.error
import urllib.request
import uuid

import azure.functions as func
from azure.core import MatchConditions
from azure.core.exceptions import ResourceExistsError, ResourceModifiedError, ResourceNotFoundError
from azure.identity import DefaultAzureCredential
from azure.storage.blob import BlobServiceClient

import brief as briefmod

app = func.FunctionApp(http_auth_level=func.AuthLevel.ANONYMOUS)

ARM = "https://management.azure.com"
ARM_API = "2025-01-01"
_cred = DefaultAzureCredential()
_blob = None

# Allow-lists: the browser only picks values from these; free text is limited to the song idea.
GENRES = {"pop": "pop", "rock": "rock, electric guitar, drums", "folk": "acoustic folk, acoustic guitar", "ballad": "ballad, piano",
          "lofi": "lo-fi, chill, mellow beats", "jazz": "jazz, warm", "electronic": "electronic, synth", "classical": "cinematic orchestral, strings",
          "hiphop": "hip hop, groove", "country": "country, acoustic guitar", "rnb": "R&B, smooth"}
MOODS = {"gentle": "gentle, soft, calm", "uplifting": "uplifting, bright, hopeful", "melancholic": "melancholic, wistful",
         "energetic": "energetic, driving", "dreamy": "dreamy, airy", "romantic": "romantic, warm", "epic": "epic, powerful"}
VOCALS = {"male": "male vocal", "female": "female vocal", "instrumental": None}
LANGS = {"en", "zh", "ja", "ko", "es"}
DURATIONS = (60, 120, 180, 240)      # each minute costs 1 point of the invite code's daily allowance
MAX_LYRICS_CHARS = 4000
TAG_LINE = briefmod.TAG_LINE


class ApiError(Exception):
    def __init__(self, status, msg):
        super().__init__(msg)
        self.status, self.msg = status, msg


def cfg(name, default=None):
    v = os.environ.get(name, default)
    if v is None:
        raise ApiError(500, f"server setting {name} is missing")
    return v


def reply(obj, status=200, headers=None):
    return func.HttpResponse(json.dumps(obj, ensure_ascii=False), status_code=status, mimetype="application/json",
                             headers={"Cache-Control": "no-store", **(headers or {})})


def container():
    global _blob
    if _blob is None:
        _blob = BlobServiceClient(f"https://{cfg('STORAGE_ACCOUNT')}.blob.core.windows.net", credential=_cred)
    return _blob.get_container_client(cfg("CONTAINER", "songs"))


def put_json(name, obj):
    container().upload_blob(name, json.dumps(obj, ensure_ascii=False).encode("utf-8"), overwrite=True)


def get_json(name):
    try:
        return json.loads(container().download_blob(name).readall())
    except ResourceNotFoundError:
        return None


def token(scope):
    return _cred.get_token(scope).token


def arm(method, path, body=None):
    url = f"{ARM}/subscriptions/{cfg('SUBSCRIPTION_ID')}/resourceGroups/{cfg('RESOURCE_GROUP')}/providers/Microsoft.App/{path}"
    url += ("&" if "?" in url else "?") + f"api-version={ARM_API}"
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": f"Bearer {token(ARM + '/.default')}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            raw = r.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        logging.error("ARM %s %s -> %s %s", method, path, e.code, e.read()[:500])
        raise ApiError(502, "could not reach the generation service")


# ------------------------------------------------------------------------------------------------------ invite codes / quota
def invite_limit(code):
    """INVITE_CODES = 'code1:5,code2:10' -> points per day for that code (1 point = 1 minute of music) (None = unknown code)."""
    found = None
    for item in cfg("INVITE_CODES", "").split(","):
        c, _, n = item.strip().partition(":")
        if c and hmac.compare_digest(c.encode(), code.encode()):           # no early exit: constant time per entry
            found = int(n or 1)
    return found


def quota_blob(code):
    return f"quota/{hashlib.sha256(code.encode()).hexdigest()[:20]}-{datetime.date.today():%Y%m%d}.json"


# Both are app settings so they can be changed from Terraform without code edits:
#   LOCKOUT_MAX_FAILS  wrong invite codes allowed per client IP and UTC hour (default 8)
#   LOCKOUT_RESET      any string; changing it starts fresh counters for everybody (clears an existing lockout immediately)
MAX_FAILS_PER_HOUR = int(os.environ.get("LOCKOUT_MAX_FAILS", "8"))


def client_ip(req):
    """The address Azure's front end saw. X-Forwarded-For may start with values the client made up; the platform appends the real one LAST."""
    xff = req.headers.get("X-Forwarded-For", "")
    last = xff.split(",")[-1].strip() if xff else ""
    m = re.fullmatch(r"(\d+\.\d+\.\d+\.\d+):\d+", last) or re.fullmatch(r"\[([0-9a-fA-F:]+)\]:\d+", last)   # strip a port
    return (m.group(1) if m else last) or "unknown"


def fail_blob(ip):
    key = f"{os.environ.get('LOCKOUT_RESET', '')}|{ip}"
    return f"lockout/{hashlib.sha256(key.encode()).hexdigest()[:20]}-{datetime.datetime.utcnow():%Y%m%d%H}.json"


def check_lockout(ip):
    data = get_json(fail_blob(ip))
    if data and data.get("fails", 0) >= MAX_FAILS_PER_HOUR:
        raise ApiError(429, "Too many wrong invite codes from your network. Please try again in a while (the counter resets at the top of every hour, UTC).")


def record_failure(ip):
    name = fail_blob(ip)
    data = get_json(name) or {"fails": 0}
    put_json(name, {"fails": data.get("fails", 0) + 1})       # not atomic: a burst may under-count slightly, which is fine here


def take_quota(code, limit, cost):
    """Atomically spend `cost` points of this code's daily allowance (ETag compare-and-swap on a small blob)."""
    name = quota_blob(code)
    for _ in range(8):
        try:
            blob = container().download_blob(name)
            used, etag = json.loads(blob.readall())["used"], blob.properties.etag
        except ResourceNotFoundError:
            used, etag = 0, None
        if used + cost > limit:
            raise ApiError(429, f"Not enough points today: this song costs {cost}, you have {max(0, limit - used)} left "
                                f"(daily allowance {limit}; 1 point = 1 minute of music). Choose a shorter song or try tomorrow.")
        data = json.dumps({"used": used + cost}).encode()
        try:
            if etag is None:
                container().upload_blob(name, data, overwrite=False)
            else:
                container().get_blob_client(name).upload_blob(data, overwrite=True, etag=etag, match_condition=MatchConditions.IfNotModified)
            return used + cost
        except (ResourceExistsError, ResourceModifiedError):
            continue
    raise ApiError(503, "busy, please try again")


def refund_quota(code, cost):
    try:
        name = quota_blob(code)
        used = json.loads(container().download_blob(name).readall())["used"]
        put_json(name, {"used": max(0, used - cost)})
    except Exception:
        pass


# ------------------------------------------------------------------------------------------------------ request parsing
def parse_request(body):
    code = str(body.get("code", "")).strip()
    idea = re.sub(r"\s+", " ", str(body.get("idea", ""))).strip()
    if not code:
        raise ApiError(401, "An invite code is required.")
    if len(idea) > 200 or (len(idea) < 2 and not str(body.get("lyrics") or "").strip()):
        raise ApiError(400, "Describe your song in 2-200 characters (or provide lyrics).")
    genre = body.get("genre") or "pop"
    moods = body.get("moods") or []
    vocal = body.get("vocal") or "female"
    lang = body.get("language") or "en"
    try:
        duration = int(body.get("duration") or 60)
    except (TypeError, ValueError):
        raise ApiError(400, "Invalid duration.")
    bpm = body.get("bpm")
    if genre not in GENRES or vocal not in VOCALS or lang not in LANGS or duration not in DURATIONS:
        raise ApiError(400, "Invalid style option.")
    if not isinstance(moods, list) or len(moods) > 3 or any(m not in MOODS for m in moods):
        raise ApiError(400, "Invalid mood option.")
    if bpm in (None, "", "auto"):
        bpm = None
    else:
        try:
            bpm = int(bpm)
        except (TypeError, ValueError):
            raise ApiError(400, "Invalid BPM.")
        if not 40 <= bpm <= 200:
            raise ApiError(400, "BPM must be between 40 and 200.")
    lyrics = str(body.get("lyrics") or "").replace("\r\n", "\n").strip()
    auto_tags = body.get("auto_tags", True) is not False
    if lyrics:
        if vocal == "instrumental":
            raise ApiError(400, "Lyrics cannot be combined with an instrumental song.")
        if body.get("rights") is not True:
            raise ApiError(400, "Please confirm that you wrote these lyrics or have the right to use them.")
        if len(lyrics) > MAX_LYRICS_CHARS:
            raise ApiError(400, f"Lyrics are too long (max {MAX_LYRICS_CHARS} characters).")
        lines = sung_lines(lyrics)
        if lines < 2:
            raise ApiError(400, "Please write at least 2 lines of lyrics.")
        if lines > max(10, duration // 3):
            raise ApiError(400, f"Too many lines ({lines}) for a {duration}-second song. Choose a longer length or shorten the lyrics "
                                f"(about {max(4, duration // 8)} lines fit well).")
    tags = [GENRES[genre]] + [MOODS[m] for m in moods] + ([VOCALS[vocal]] if VOCALS[vocal] else [])
    return dict(code=code, idea=idea, lyrics=lyrics, auto_tags=auto_tags, cost=duration // 60, tags=tags, lang=lang, duration=duration, bpm=bpm, instrumental=vocal == "instrumental")


def sung_lines(lyrics):
    return sum(1 for l in lyrics.splitlines() if l.strip() and not TAG_LINE.match(l))


def b64(text):
    return "b64:" + base64.b64encode(text.encode("utf-8")).decode("ascii")


# ------------------------------------------------------------------------------------------------------ job
def running_executions(job):
    items = arm("GET", f"jobs/{job}/executions").get("value", [])
    return sum(1 for e in items if (e.get("properties") or {}).get("status") in ("Running", "Processing", "Pending"))


def start_job(job, song_id, req, brief):
    spec = arm("GET", f"jobs/{job}")["properties"]["template"]["containers"][0]
    keep = [e for e in spec.get("env", []) if e["name"] in ("STORAGE_ACCOUNT", "CONTAINER", "AZURE_CLIENT_ID")]
    bpm = req["bpm"] or brief.get("bpm")
    values = {"PROMPT": b64(brief["caption"]), "LYRICS": b64(brief["lyrics"]), "DURATION_SEC": req["duration"],
              "V15_SEEDS": random.randint(1, 2**31 - 1), "V15_VARIANTS": "sft_lm", "V15_LANG": req["lang"],
              "V15_INSTRUMENTAL": "1" if req["instrumental"] else "0", "V15_PARTS": "0", "V15_WAV": "0", "OUT_PREFIX": f"web/{song_id}"}
    if bpm:
        values["BPM"] = bpm
    env = keep + [{"name": k, "value": str(v)} for k, v in values.items()]
    body = {"containers": [{"name": spec["name"], "image": spec["image"], "resources": spec["resources"], "env": env}]}
    out = arm("POST", f"jobs/{job}/start", body)
    return out.get("name") or str(out.get("id", "")).rsplit("/", 1)[-1]


# ------------------------------------------------------------------------------------------------------ routes
@app.route(route="songs", methods=["POST"])
def create_song(req: func.HttpRequest) -> func.HttpResponse:
    try:
        try:
            body = req.get_json()
        except ValueError:
            raise ApiError(400, "Invalid JSON.")
        ip = client_ip(req)
        check_lockout(ip)                                                    # before anything else: a locked-out client learns nothing
        r = parse_request(body if isinstance(body, dict) else {})
        limit = invite_limit(r["code"])
        if limit is None:
            record_failure(ip)
            time.sleep(1)                                                   # slow down code guessing a little
            raise ApiError(401, "Invalid invite code.")
        job = cfg("GEN_JOB")
        if running_executions(job) >= int(cfg("MAX_CONCURRENT", "1")):
            raise ApiError(429, "The GPU is busy with another song. Please try again in about 15 minutes.")
        used = take_quota(r["code"], limit, r["cost"])
        try:
            tok = token("https://cognitiveservices.azure.com/.default")
            if r["lyrics"]:
                brief = briefmod.make_brief_from_lyrics(cfg("AI_ENDPOINT"), cfg("AI_MODEL"), tok, r["lyrics"], r["idea"], r["tags"],
                                                        r["duration"], r["lang"], r["auto_tags"])
            else:
                brief = briefmod.make_brief(cfg("AI_ENDPOINT"), cfg("AI_MODEL"), tok, r["idea"], r["tags"], r["duration"], r["lang"],
                                            r["instrumental"])
            song_id = uuid.uuid4().hex
            execution = start_job(job, song_id, r, brief)
        except Exception:
            refund_quota(r["code"], r["cost"])
            raise
        put_json(f"web/{song_id}/meta.json", {"id": song_id, "execution": execution, "created": time.time(), "title": brief["title"],
                                                "caption": brief["caption"], "lyrics": brief["lyrics"], "bpm": brief.get("bpm"),
                                                "duration": r["duration"], "idea": r["idea"], "own_lyrics": bool(r["lyrics"]),
                                                "tags_added": brief.get("tags_added")})
        logging.info("song %s started (execution %s)", song_id, execution)
        return reply({"id": song_id, "title": brief["title"], "cost": r["cost"], "remaining": limit - used}, 202)
    except briefmod.BriefError as e:
        return reply({"error": str(e)}, e.status)
    except ApiError as e:
        return reply({"error": e.msg}, e.status)
    except Exception:
        logging.exception("create_song failed")
        return reply({"error": "Something went wrong. Please try again."}, 500)


def valid_id(song_id):
    return bool(re.fullmatch(r"[0-9a-f]{32}", song_id or ""))


@app.route(route="songs/{song_id}", methods=["GET"])
def song_status(req: func.HttpRequest) -> func.HttpResponse:
    try:
        song_id = req.route_params.get("song_id")
        meta = get_json(f"web/{song_id}/meta.json") if valid_id(song_id) else None
        if not meta:
            raise ApiError(404, "Unknown song.")
        out = {"id": song_id, "title": meta["title"], "lyrics": meta["lyrics"], "caption": meta["caption"], "bpm": meta.get("bpm"),
               "elapsed": int(time.time() - meta["created"])}
        done = get_json(f"web/{song_id}/status.json")
        if done:
            out.update(state="done" if done.get("state") == "done" else "failed", seconds=done.get("seconds"))
        else:
            status = (arm("GET", f"jobs/{cfg('GEN_JOB')}/executions/{meta['execution']}").get("properties") or {}).get("status")
            if status in ("Failed", "Stopped", "Degraded") or (status == "Succeeded" and out["elapsed"] > 60):
                out["state"] = "failed"
            else:
                out["state"] = "running" if out["elapsed"] > 30 else "queued"
        if out["state"] == "failed":
            out["error"] = "Generation failed. Please try again."
        return reply(out)
    except ApiError as e:
        return reply({"error": e.msg}, e.status)
    except Exception:
        logging.exception("song_status failed")
        return reply({"error": "Something went wrong."}, 500)


@app.route(route="songs/{song_id}/audio", methods=["GET"])
def song_audio(req: func.HttpRequest) -> func.HttpResponse:
    song_id = req.route_params.get("song_id")
    if not valid_id(song_id):
        return reply({"error": "Unknown song."}, 404)
    try:
        data = container().download_blob(f"web/{song_id}/song.mp3").readall()
    except ResourceNotFoundError:
        return reply({"error": "Not ready."}, 404)
    except Exception:
        logging.exception("song_audio failed")
        return reply({"error": "Something went wrong."}, 500)
    headers = {"Accept-Ranges": "bytes", "Cache-Control": "private, max-age=3600",
               "Content-Disposition": f'inline; filename="song-{song_id[:8]}.mp3"'}
    m = re.fullmatch(r"bytes=(\d*)-(\d*)", req.headers.get("Range", ""))
    if m and (m.group(1) or m.group(2)):
        size = len(data)
        start = int(m.group(1)) if m.group(1) else max(0, size - int(m.group(2)))
        end = min(int(m.group(2)), size - 1) if m.group(1) and m.group(2) else size - 1
        if start >= size or start > end:
            return func.HttpResponse(status_code=416, headers={"Content-Range": f"bytes */{size}"})
        headers["Content-Range"] = f"bytes {start}-{end}/{size}"
        return func.HttpResponse(data[start:end + 1], status_code=206, mimetype="audio/mpeg", headers=headers)
    return func.HttpResponse(data, mimetype="audio/mpeg", headers=headers)
