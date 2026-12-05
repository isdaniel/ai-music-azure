#!/usr/bin/env python3
"""songcli - idea -> lyrics (Azure OpenAI) -> song (ACE-Step v1.5 on Azure GPU) -> MP3 on your disk.  Standard library only.

Normally you do not call this directly; use the wrappers (they load the Azure resource names from config first):
    bash infra/song.sh   "a gentle lullaby about the night" -d 240        PowerShell:  .\\infra\\song.ps1 "..." -Duration 240
    bash infra/lyrics.sh "a gentle lullaby about the night" -d 240        PowerShell:  .\\infra\\lyrics.ps1 "..."
    bash infra/fetch-song.sh <blob> [out]                                 (legacy fetch scripts also still work)

Sub-commands:  song | lyrics | fetch | check      (python songcli.py <cmd> -h  for options)
Requires: Azure CLI logged in (az login), Python 3.8+. Resource names come from environment variables set by the wrappers:
    RG ENV_NAME IDENTITY ACR SA GEN_JOB FETCH_JOB IMG_V15 IMG_BASE   (+ optional AI_ENDPOINT / AI_MODEL for the lyrics LLM)
"""
import argparse, base64, datetime, hashlib, json, os, random, re, shutil, subprocess, sys, time, urllib.error, urllib.request

if hasattr(sys.stdout, "reconfigure"):                       # Chinese lyrics must not crash a cp1252 console
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")


# ----------------------------------------------------------------------------------------------- helpers
def info(msg=""):
    print(msg, flush=True)


def die(msg, code=1):
    print(f"ERROR: {msg}", file=sys.stderr, flush=True)
    sys.exit(code)


def cfg(name, default=None, required=False):
    v = os.environ.get(name) or default
    if required and not v:
        die(f"missing setting {name}. Run through infra/song.sh or infra/song.ps1 (they load infra/config first).")
    return v


class AzError(RuntimeError):
    pass


def az(*args, check=True, timeout=900):
    """Run the Azure CLI, return stdout (str). Never uses a shell string: args are passed as a list."""
    exe = shutil.which("az")
    if not exe:
        die("Azure CLI ('az') not found in PATH. Install it from https://aka.ms/installazurecli and run 'az login'.")
    args = [str(a) for a in args]
    if os.name == "nt" and sum(len(a) + 3 for a in args) > 7600:     # az is az.cmd: cmd.exe caps a command line at 8191 chars
        raise AzError("command line too long for Windows cmd.exe (are the lyrics extremely long?)")
    env = dict(os.environ, PYTHONUTF8="1", PYTHONIOENCODING="utf-8", AZURE_CORE_ONLY_SHOW_ERRORS="true")
    p = subprocess.run([exe] + args, capture_output=True, env=env, timeout=timeout)
    out = p.stdout.decode("utf-8", "replace")
    if check and p.returncode != 0:
        raise AzError(f"az {' '.join(args[:4])} ... failed (exit {p.returncode}): {p.stderr.decode('utf-8', 'replace').strip()[:600]}")
    return out


def az_try(*args, **kw):
    try:
        return az(*args, **kw)
    except (AzError, subprocess.TimeoutExpired):
        return ""


def b64(text):
    return "b64:" + base64.b64encode(text.encode("utf-8")).decode("ascii")


# ----------------------------------------------------------------------------------------------- languages / text
LANG_NAMES = {
    "en": "English", "zh": "Traditional Chinese (繁體中文)", "zh-cn": "Simplified Chinese (简体中文)", "ja": "Japanese",
    "ko": "Korean", "es": "Spanish", "fr": "French", "de": "German", "pt": "Portuguese", "it": "Italian", "ru": "Russian",
}


def detect_language(text):
    if re.search(r"[぀-ヿ]", text):
        return "ja"
    if re.search(r"[가-힯]", text):
        return "ko"
    if re.search(r"[一-鿿]", text):
        return "zh"
    return "en"


def slugify(text):
    s = re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")[:32]
    return s or "song"


SYSTEM_PROMPT = """You are a professional songwriter and a prompt engineer for ACE-Step, a text-to-music model. Turn the user's short idea into ONE complete song brief.

Return ONLY a JSON object with exactly these keys:
{"title": "...", "caption": "...", "lyrics": "...", "bpm": 70, "language": "en"}

CAPTION (always English, comma-separated tags, at most 300 characters):
- Cover several dimensions: genre/style, mood, 2-4 instruments, vocal description (e.g. "soft male vocal, breathy"), tempo feel, production texture (warm, airy, intimate, polished ...).
- Be specific ("sad piano ballad, breathy female vocal" beats "a sad song"). Never mix contradicting words (do not combine "gentle" with "aggressive"). No artist names.
- If the idea asks for a calm or soft mood, keep EVERY word of the caption consistent with it.

LYRICS (written in {language_name}):
- Structure tags on their own line in square brackets: [Intro], [Verse], [Pre-Chorus], [Chorus], [Bridge], [Outro]. A tag may carry ONE short style hint, e.g. [Chorus - soft] or [Bridge - whispered]; never stack hints.
- Separate sections with a blank line; a section must not bleed into the next one.
- About {lines} sung lines in total for a {duration}-second song. Do not exceed it.
- 6-10 syllables per line (Chinese/Japanese: 5-10 characters). Lines in the same position of each verse/chorus should have similar length. Every line must be singable in one breath.
- One core metaphor for the whole song. No stacked adjectives and no cliches such as "neon skies", "electric hearts", "endless dreams". Concrete images, simple words, consistent rhyme where natural.
- The chorus is the emotional center and repeats with identical text 2-3 times.
- The mood of the words must match the caption (calm idea => calm words, no shouting). Use lowercase unless emphasis is truly wanted (UPPERCASE is sung louder).
- Parentheses mean backing vocals; use sparingly.
{instrumental_rule}
BPM: an integer from 40 to 200 that fits the mood (calm ballad 60-80). "language": ISO code of the lyrics (en, zh, ja, ko, es, fr, de, ...).
Return nothing outside the JSON."""


# ----------------------------------------------------------------------------------------------- Azure OpenAI (lyrics)
def resolve_llm():
    """Endpoint + deployment for the lyrics LLM: AI_ENDPOINT/AI_MODEL if set, else the first usable chat deployment in the subscription."""
    ep, model = os.environ.get("AI_ENDPOINT"), os.environ.get("AI_MODEL")
    if ep and model:
        return ep.rstrip("/"), model
    info("Looking for an Azure OpenAI / AI Foundry chat deployment in this subscription ...")
    try:
        accounts = json.loads(az("cognitiveservices", "account", "list", "--query",
                                 "[?kind=='OpenAI' || kind=='AIServices'].{n:name,rg:resourceGroup,sub:properties.customSubDomainName}",
                                 "-o", "json") or "[]")
    except AzError:
        accounts = []
    prefer = [r"gpt-5\.\d+$", r"gpt-5$", r"gpt-4\.1$", r"gpt-4o$", r"gpt-4\.1-mini$", r"gpt-5-mini$", r"gpt-4o-mini$", r"gpt-"]
    best = None
    for a in accounts:
        try:
            deps = json.loads(az("cognitiveservices", "account", "deployment", "list", "-n", a["n"], "-g", a["rg"], "--query",
                                 "[?properties.provisioningState=='Succeeded'].{n:name,m:properties.model.name}", "-o", "json") or "[]")
        except AzError:
            continue
        for d in deps:
            m = (d.get("m") or "").lower()
            if not m.startswith("gpt") or any(x in m for x in ("audio", "realtime", "image", "embedding", "nano", "tts", "transcribe")):
                continue
            rank = next((i for i, pat in enumerate(prefer) if re.match(pat, m)), len(prefer))
            if best is None or rank < best[0]:
                best = (rank, f"https://{a['sub'] or a['n']}.openai.azure.com", d["n"], a["n"])
    if not best:
        return None, None
    info(f"  using Azure OpenAI deployment '{best[2]}' on account '{best[3]}' (override with AI_ENDPOINT / AI_MODEL)")
    return best[1], best[2]


def llm_chat_json(endpoint, model, system, user):
    token = az("account", "get-access-token", "--resource", "https://cognitiveservices.azure.com", "--query", "accessToken", "-o", "tsv").strip()
    url = f"{endpoint}/openai/v1/chat/completions"
    body = {"model": model, "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
            "response_format": {"type": "json_object"}, "max_completion_tokens": 8000}
    if re.match(r"(gpt-5|o\d)", model):
        body["reasoning_effort"] = "low"
    last = ""
    for attempt in range(4):
        req = urllib.request.Request(url, data=json.dumps(body).encode("utf-8"), method="POST",
                                     headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=240) as r:
                data = json.loads(r.read().decode("utf-8"))
            return data["choices"][0]["message"]["content"]
        except urllib.error.HTTPError as e:
            last = e.read().decode("utf-8", "replace")[:500]
            if e.code == 400 and "reasoning_effort" in body:       # older models: drop the optional parameter and retry
                body.pop("reasoning_effort"); continue
            if e.code == 400 and "response_format" in body and "response_format" in last:
                body.pop("response_format"); continue
            if e.code in (429, 500, 502, 503):
                time.sleep(5 * (attempt + 1)); continue
            if e.code in (401, 403):
                raise AzError(f"Azure OpenAI refused the request ({e.code}). Your account needs the 'Cognitive Services OpenAI User' "
                              f"(or 'Azure AI User') role on that resource. {last}")
            raise AzError(f"Azure OpenAI error {e.code}: {last}")
        except (urllib.error.URLError, TimeoutError) as e:
            last = str(e); time.sleep(5)
    raise AzError(f"Azure OpenAI call failed: {last}")


def parse_brief_json(text):
    t = text.strip()
    t = re.sub(r"^```(?:json)?\s*|\s*```$", "", t)
    try:
        return json.loads(t)
    except ValueError:
        a, b = t.find("{"), t.rfind("}")
        if a >= 0 and b > a:
            return json.loads(t[a:b + 1])
        raise


def make_lyrics_with_llm(idea, duration, lang, style, instrumental, user_lyrics=None):
    endpoint, model = resolve_llm()
    if not endpoint:
        return None
    lines = max(4, min(60, round(duration / 8)))
    rule = ("- INSTRUMENTAL song: set \"lyrics\" to exactly \"[Instrumental]\" and design the caption for an instrumental piece: "
            "NO vocal, voice, singer or choir words anywhere in the caption.\n"
            if instrumental else "")
    system = (SYSTEM_PROMPT.replace("{language_name}", LANG_NAMES.get(lang, lang)).replace("{lines}", str(lines))
              .replace("{duration}", str(int(duration))).replace("{instrumental_rule}", rule))
    user = f"Song idea: {idea}\nTarget length: {int(duration)} seconds\nLyrics language code: {lang}\n"
    if style:
        user += f"Extra style tags requested by the user (include them in the caption): {style}\n"
    if user_lyrics:
        user += ("The user ALREADY HAS lyrics (below). Do not rewrite them: return them unchanged in \"lyrics\", and craft the caption, "
                 f"title and bpm to fit their mood.\n--- LYRICS ---\n{user_lyrics}\n--- END ---\n")
    info(f"Writing the song brief with Azure OpenAI ({model}) ...")
    raw = llm_chat_json(endpoint, model, system, user)
    brief = parse_brief_json(raw)
    for k in ("caption", "lyrics"):
        if not isinstance(brief.get(k), str):
            raise AzError(f"LLM answer is missing '{k}': {raw[:300]}")
    brief["lyrics"] = brief["lyrics"].replace("\\n", "\n").replace("\r\n", "\n").strip()
    brief["caption"] = brief["caption"].strip()
    return brief


VOCAL_WORDS = re.compile(r"vocal|voice|sing|choir|lyric|whisper|falsetto|rap\b|harmon", re.I)


def tidy_caption(caption, style, instrumental):
    """Merge the user's style tags into the caption without duplicates; strip vocal descriptors for instrumentals."""
    tags = [t.strip() for t in re.split(r"[,\n]", caption or "") if t.strip()]
    seen = {t.lower() for t in tags}
    for t in [x.strip() for x in re.split(r"[,\n]", style or "") if x.strip()]:
        if t.lower() not in seen:
            tags.append(t)
            seen.add(t.lower())
    if instrumental:
        tags = [t for t in tags if not VOCAL_WORDS.search(t)]
        if "instrumental" not in {t.lower() for t in tags}:
            tags.append("instrumental")
    return (", ".join(tags) or "pop, melodic, clear vocal")[:500]


def clip_lyrics(lyrics, limit=4000):
    if len(lyrics) <= limit:
        return lyrics
    cut = lyrics[:limit]
    return cut[:cut.rfind("\n\n")] if "\n\n" in cut else cut


# ----------------------------------------------------------------------------------------------- brief (idea -> caption+lyrics)
def read_lyrics_arg(a):
    if a.lyrics_file:
        with open(a.lyrics_file, encoding="utf-8-sig") as f:
            return f.read().strip()
    if a.lyrics:
        return a.lyrics.replace("\\n", "\n").strip()
    return ""


def build_brief(a, duration):
    idea = (a.idea or "").strip()
    user_lyrics = read_lyrics_arg(a)
    if not idea and not user_lyrics:
        die("give a song idea, e.g.  song.sh \"a gentle lullaby about the night\"  (or --lyrics-file FILE)")
    lang = a.language or detect_language(idea + user_lyrics)
    style = (a.style or "").strip()
    brief = None
    if not a.no_llm:
        try:
            brief = make_lyrics_with_llm(idea or "a song for these lyrics", duration, lang, style, a.instrumental, user_lyrics or None)
            if brief is None:
                info("No Azure OpenAI deployment found - continuing without the LLM (see README: 'Lyrics with Azure OpenAI').")
        except (AzError, ValueError) as e:
            info(f"LLM step failed: {e}")
    if brief is None:
        if not a.instrumental and not user_lyrics:
            die("no lyrics available: the LLM is not usable. Pass --lyrics / --lyrics-file, use --instrumental, "
                "or set AI_ENDPOINT and AI_MODEL (README: 'Lyrics with Azure OpenAI').")
        brief = {"title": idea[:40] or "song", "caption": idea, "lyrics": "", "bpm": None, "language": lang}
    # final lyrics: the user's own win; instrumental overrides everything
    if a.instrumental:
        brief["lyrics"] = "[Instrumental]"
    elif user_lyrics:
        brief["lyrics"] = user_lyrics
    brief["lyrics"] = clip_lyrics(brief["lyrics"])
    brief["caption"] = tidy_caption(brief["caption"], style, a.instrumental)
    brief["language"] = brief.get("language") or lang
    # ACE-Step wants the base ISO code ("zh", not "zh-cn")
    brief["language_used"] = (a.language or brief["language"] or "en").split("-")[0].lower()
    return brief


def save_brief(out_dir, brief, idea):
    os.makedirs(out_dir, exist_ok=True)
    with open(os.path.join(out_dir, "lyrics.txt"), "w", encoding="utf-8") as f:
        f.write(brief["lyrics"] + "\n")
    with open(os.path.join(out_dir, "caption.txt"), "w", encoding="utf-8") as f:
        f.write(brief["caption"] + "\n")
    with open(os.path.join(out_dir, "brief.json"), "w", encoding="utf-8") as f:
        json.dump(dict(brief, idea=idea), f, ensure_ascii=False, indent=2)


def show_brief(brief):
    info("\n" + "=" * 70)
    info(f"TITLE   : {brief.get('title', '')}")
    info(f"CAPTION : {brief['caption']}")
    info(f"BPM     : {brief.get('bpm')}   LANGUAGE: {brief.get('language')}")
    info("-" * 70)
    info(brief["lyrics"])
    info("=" * 70 + "\n")


REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def out_dir_for(a, idea):
    """-o DIR is used as given; otherwise <repo>/output/<yyyymmdd-hhmmss>-<idea>."""
    if a.out:
        return os.path.abspath(a.out)
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    return os.path.join(REPO_ROOT, "output", f"{stamp}-{slugify(idea)}")


# ----------------------------------------------------------------------------------------------- Container Apps jobs
RG = lambda: cfg("RG", "rg-aimusic-test")


def wait_job(job, ex, timeout_s, what):
    deadline, last, t0, beat = time.time() + timeout_s, None, time.time(), 0
    while time.time() < deadline:
        try:
            st = az("containerapp", "job", "execution", "show", "-n", job, "-g", RG(), "--job-execution-name", ex,
                    "--query", "properties.status", "-o", "tsv").strip()
        except (AzError, subprocess.TimeoutExpired):
            st = "(transient error, retrying)"
        elapsed = int(time.time() - t0)
        if st != last or elapsed - beat >= 120:
            info(f"  [{elapsed // 60:>2d}:{elapsed % 60:02d}] {what}: {st}")
            last, beat = st, elapsed
        if st in ("Succeeded", "Failed", "Stopped", "Degraded"):
            return st
        time.sleep(30)
    return "Timeout"


def workspace_id():
    return az("containerapp", "env", "show", "-n", cfg("ENV_NAME", "cae-aimusic"), "-g", RG(), "--query",
              "properties.appLogsConfiguration.logAnalyticsConfiguration.customerId", "-o", "tsv").strip()


def la_rows(ws, ex, where, limit_s):
    """Rows of the job's console log matching `where` (Log Analytics ingestion lags the job by 1-3 minutes)."""
    kql = (f"ContainerAppConsoleLogs_CL | where ContainerGroupName_s startswith '{ex}' | where {where} "
           f"| order by TimeGenerated asc | project Log_s")
    out = az("monitor", "log-analytics", "query", "-w", ws, "--analytics-query", kql, "-o", "json", timeout=limit_s)
    return [r.get("Log_s", "") for r in (json.loads(out) if out.strip() else [])]


# ----------------------------------------------------------------------------------------------- fetch (private blob -> local file)
def assemble(rows):
    """('ok', bytes) | ('wait', progress-text) | ('bad', reason) from B64 protocol lines."""
    hdr, chunks = None, {}
    for r in rows:
        m = re.match(r"B64BEGIN (\S+) (\d+)", r)
        if m:
            hdr = (m.group(1), int(m.group(2)))
            continue
        m = re.match(r"B64:(\d{5}):(.*)$", r)
        if m:
            chunks[int(m.group(1))] = m.group(2)
    if not hdr:
        return "wait", "no header yet"
    need = -(-hdr[1] // 3000)
    if len(chunks) != need:
        return "wait", f"{len(chunks)}/{need} chunks"
    data = base64.b64decode("".join(chunks[i] for i in range(need)))
    if hashlib.sha256(data).hexdigest() != hdr[0]:
        return "bad", "sha256 mismatch"
    return "ok", data


def ensure_fetch_job(blob):
    fjob, acr, rg = cfg("FETCH_JOB", "job-aimusic-fetch"), cfg("ACR", required=True), RG()
    image = f"{acr}.azurecr.io/{cfg('IMG_BASE', 'aimusic:v5')}"
    if az_try("containerapp", "job", "show", "-n", fjob, "-g", rg, "--query", "name", "-o", "tsv").strip():
        az("containerapp", "job", "update", "-n", fjob, "-g", rg, "--image", image, "--command", "python", "--args", "fetch.py", blob, "-o", "none")
    else:
        idr = az("identity", "show", "-n", cfg("IDENTITY", "id-aimusic"), "-g", rg, "--query", "id", "-o", "tsv").strip()
        cid = az("identity", "show", "-n", cfg("IDENTITY", "id-aimusic"), "-g", rg, "--query", "clientId", "-o", "tsv").strip()
        az("containerapp", "job", "create", "-n", fjob, "-g", rg, "--environment", cfg("ENV_NAME", "cae-aimusic"),
           "--workload-profile-name", "Consumption", "--trigger-type", "Manual", "--replica-timeout", "900", "--replica-retry-limit", "0",
           "--replica-completion-count", "1", "--parallelism", "1", "--image", image, "--cpu", "1", "--memory", "2Gi",
           "--registry-server", f"{acr}.azurecr.io", "--registry-identity", idr, "--mi-user-assigned", idr,
           "--command", "python", "--args", "fetch.py", blob,
           "--env-vars", f"STORAGE_ACCOUNT={cfg('SA', required=True)}", "CONTAINER=songs", f"AZURE_CLIENT_ID={cid}", "-o", "none")
    return fjob


def fetch_blob(blob, dest):
    fjob = ensure_fetch_job(blob)
    ex = az("containerapp", "job", "start", "-n", fjob, "-g", RG(), "--query", "name", "-o", "tsv").strip().splitlines()[-1]
    st = wait_job(fjob, ex, 1200, f"download job for {os.path.basename(blob)}")
    if st != "Succeeded":
        raise AzError(f"download job ended with status {st}")
    az_try("extension", "add", "-n", "log-analytics", "-y", "-o", "none")
    ws, deadline, note = workspace_id(), time.time() + 900, ""
    while time.time() < deadline:
        state, payload = assemble(la_rows(ws, ex, "Log_s startswith 'B64'", 300))
        if state == "ok":
            os.makedirs(os.path.dirname(os.path.abspath(dest)), exist_ok=True)
            with open(dest, "wb") as f:
                f.write(payload)
            return len(payload)
        if state == "bad":
            raise AzError(f"download verification failed: {payload}")
        if payload != note:
            info(f"    waiting for log ingestion ({payload}) ...")
            note = payload
        time.sleep(20)
    raise AzError("timed out waiting for the downloaded data to appear in Log Analytics")


def stitch_wavs(parts, dest):
    import wave
    params, frames = None, []
    for p in parts:
        with wave.open(p, "rb") as w:
            if params is None:
                params = w.getparams()
            elif w.getparams()[:3] != params[:3]:
                raise AzError("WAV parts have different formats")
            frames.append(w.readframes(w.getnframes()))
    with wave.open(dest, "wb") as wo:
        wo.setparams(params)
        wo.writeframes(b"".join(frames))


# ----------------------------------------------------------------------------------------------- commands
def cmd_lyrics(a):
    duration = max(10, min(600, a.duration))
    brief = build_brief(a, duration)
    out_dir = out_dir_for(a, a.idea or "lyrics")
    save_brief(out_dir, brief, a.idea)
    show_brief(brief)
    info(f"Saved: {os.path.join(out_dir, 'lyrics.txt')}  (edit it, then:  song.sh --lyrics-file \"{os.path.join(out_dir, 'lyrics.txt')}\" ...)")


def cmd_check(a):
    ep, model = resolve_llm()
    if not ep:
        info("LLM: no Azure OpenAI / AI Foundry chat deployment found.")
        info("     Lyrics need one, OR pass your own lyrics (--lyrics / --lyrics-file) / --instrumental. See README: 'Lyrics with Azure OpenAI'.")
        return
    try:
        reply = llm_chat_json(ep, model, 'Reply with the JSON {"ok": true}', "ping")
        info(f"LLM: OK  ({model} @ {ep})  reply: {reply.strip()[:60]}")
    except AzError as e:
        info(f"LLM: found {model} @ {ep} but the test call failed:\n     {e}")


def cmd_fetch(a):
    n = fetch_blob(a.blob, a.out or os.path.basename(a.blob))
    info(f"saved {a.out or os.path.basename(a.blob)} ({n} bytes, sha256 ok)")


def cmd_song(a):
    t_start = time.time()
    duration = max(10, min(600, a.duration))
    count = max(1, min(8, a.count))
    out_dir = out_dir_for(a, a.idea or "song")

    # 1) brief: caption + lyrics
    brief = build_brief(a, duration)
    save_brief(out_dir, brief, a.idea)
    show_brief(brief)
    if a.lyrics_only:
        info(f"Saved to {out_dir}  (--lyrics-only: no song generated)")
        return

    # 2) start the GPU job
    gen, acr, sa, rg = cfg("GEN_JOB", "job-aimusic-gen"), cfg("ACR", required=True), cfg("SA", required=True), RG()
    if not az_try("containerapp", "job", "show", "-n", gen, "-g", rg, "--query", "name", "-o", "tsv").strip():
        die(f"job '{gen}' not found - run the one-time setup first:  bash infra/deploy.sh   (or  .\\infra\\deploy.ps1)")
    cid = az("identity", "show", "-n", cfg("IDENTITY", "id-aimusic"), "-g", rg, "--query", "clientId", "-o", "tsv").strip()
    seed = a.seed if a.seed is not None else random.randint(1, 99999)
    seeds = ",".join(str(seed + i) for i in range(count))
    variant = f"{a.model}_{'pure' if a.no_lm else 'lm'}"
    # BPM: your --bpm wins, else the tempo the LLM chose for the mood. A BPM we pass constrains the ACE-Step LM planner (it only fills
    # in fields we leave empty); without it the LM picked 150 BPM for a "gentle lullaby" in testing.
    bpm = a.bpm or brief.get("bpm")
    try:
        bpm = int(bpm) if bpm and 40 <= int(bpm) <= 200 else None
    except (TypeError, ValueError):
        bpm = None
    env = [f"PROMPT={b64(brief['caption'])}", f"LYRICS={b64(brief['lyrics'] if not a.instrumental else '')}",
           f"DURATION_SEC={int(duration)}", f"V15_SEEDS={seeds}", f"V15_VARIANTS={variant}", f"V15_LANG={brief.get('language_used') or 'en'}",
           f"V15_INSTRUMENTAL={'1' if a.instrumental else '0'}", "V15_DTYPE=float32", "V15_MP3=1", f"V15_PARTS={'1' if a.lossless else '0'}",
           f"STORAGE_ACCOUNT={sa}", "CONTAINER=songs", f"AZURE_CLIENT_ID={cid}"]
    if bpm:
        env.append(f"BPM={int(bpm)}")
    info(f"Starting the GPU job: {variant}, {int(duration)} s, seeds {seeds} (GPU node start + image pull take ~6 min; expect ~13 min in total)")
    ex = az("containerapp", "job", "start", "-n", gen, "-g", rg, "--image", f"{acr}.azurecr.io/{cfg('IMG_V15', 'aimusic-v15:v5')}",
            "--container-name", "generator", "--cpu", "8", "--memory", "56Gi", "--env-vars", *env,
            "--query", "name", "-o", "tsv").strip().splitlines()[-1]
    info(f"  execution: {ex}")
    st = wait_job(gen, ex, 3700, "generation")
    if st != "Succeeded":
        die(f"the GPU job ended with status {st}. Logs: az containerapp job logs show -n {gen} -g {rg} --execution {ex} --container generator")

    # 3) read the results from the job log (Log Analytics lags by a couple of minutes)
    az_try("extension", "add", "-n", "log-analytics", "-y", "-o", "none")
    ws, songs, deadline, failed = workspace_id(), [], time.time() + 600, []
    info("Collecting results ...")
    while time.time() < deadline:
        rows = la_rows(ws, ex, "Log_s has_any ('SONG_DONE','VARIANT_FAILED','DIT_INIT_FAILED','SUMMARY')", 300)
        songs = [json.loads(r.split("SONG_DONE ", 1)[1]) for r in rows if "SONG_DONE " in r]
        failed = [r for r in rows if "FAILED" in r]
        if any(r.startswith("SUMMARY") for r in rows):
            break
        time.sleep(20)
    if not songs:
        die("the job finished but reported no song. " + (failed[0][:300] if failed else "Check the job log (Log Analytics)."))
    for f in failed:
        info(f"  warning: {f[:200]}")

    # 4) download
    results = []
    for s in songs:
        label = f"s{s['seed']}"
        if a.lossless:
            dest = os.path.join(out_dir, f"song_{label}.wav")
            if s.get("parts"):
                tmp = []
                for i, p in enumerate(s["parts"], 1):
                    t = os.path.join(out_dir, f".part{i}_{label}.wav")
                    info(f"Downloading {label} part {i}/{len(s['parts'])} ...")
                    fetch_blob(p, t); tmp.append(t)
                stitch_wavs(tmp, dest)
                for t in tmp:
                    os.remove(t)
            else:
                info(f"Downloading {label} (WAV) ...")
                fetch_blob(s["wav"], dest)
        else:
            blob = s.get("mp3")
            if blob:
                dest = os.path.join(out_dir, f"song_{label}.mp3")
            else:
                info("  (no MP3 was produced; downloading the WAV instead)")
                blob, dest = s["wav"], os.path.join(out_dir, f"song_{label}.wav")
            info(f"Downloading {label} ...")
            fetch_blob(blob, dest)
        results.append(dict(s, file=dest))
        info(f"  -> {dest}  ({s['seconds']} s, BPM {s.get('bpm')}, key {s.get('key')})")

    with open(os.path.join(out_dir, "info.json"), "w", encoding="utf-8") as f:
        json.dump({"idea": a.idea, "variant": variant, "duration": duration, "seeds": seeds, "language": brief.get("language"),
                   "bpm_forced": a.bpm, "caption": brief["caption"], "execution": ex, "songs": results,
                   "total_seconds": round(time.time() - t_start)}, f, ensure_ascii=False, indent=2)
    info(f"\nDone in {int(time.time() - t_start) // 60} min. Output folder: {os.path.abspath(out_dir)}")
    if a.open and os.name == "nt":
        os.startfile(os.path.abspath(out_dir))


# ----------------------------------------------------------------------------------------------- CLI
def build_parser():
    p = argparse.ArgumentParser(prog="songcli", description=__doc__.split("\n\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)

    def common(s):
        s.add_argument("idea", nargs="?", default="", help="short song idea in any language, e.g. 'a gentle lullaby about the night'")
        s.add_argument("-d", "--duration", type=int, default=60, help="song length in seconds, 10-600 (default 60)")
        s.add_argument("-l", "--lyrics", default="", help="your own lyrics (use \\n for line breaks); skips the LLM lyrics")
        s.add_argument("-f", "--lyrics-file", default="", help="read your own lyrics from this UTF-8 file")
        s.add_argument("-s", "--style", default="", help="extra style tags (English), e.g. 'acoustic guitar, warm'")
        s.add_argument("-L", "--language", default="", help="lyrics language code: en, zh, ja, ko, ... (default: detected from the idea)")
        s.add_argument("--instrumental", action="store_true", help="no vocals")
        s.add_argument("--no-llm", action="store_true", help="do not call Azure OpenAI (needs --lyrics/--lyrics-file or --instrumental)")
        s.add_argument("-o", "--out", default="", help="output folder (default: <repo>/output/<time>-<idea>)")
        s.add_argument("--request", default="", help="read all options from a JSON file (used by the PowerShell wrappers)")

    s = sub.add_parser("song", help="idea -> lyrics -> song -> MP3 on disk")
    common(s)
    s.add_argument("-n", "--count", type=int, default=1, help="how many candidates (different seeds) in one GPU run, 1-8")
    s.add_argument("--seed", type=int, default=None, help="first seed (default random; it is printed so you can reproduce)")
    s.add_argument("--model", choices=["turbo", "sft"], default="turbo", help="turbo = fast (default); sft = slower, more detail")
    s.add_argument("--no-lm", action="store_true", help="switch the ACE-Step LM planner off: the model gets exactly caption/lyrics/BPM")
    s.add_argument("--bpm", type=int, default=0, help="force a tempo (default: chosen by the LM planner)")
    s.add_argument("--lossless", action="store_true", help="download WAV instead of MP3 (much slower: goes through the log channel)")
    s.add_argument("--lyrics-only", action="store_true", help="only write the lyrics + caption, no GPU run")
    s.add_argument("--open", action="store_true", help="open the output folder when done (Windows)")
    s.set_defaults(fn=cmd_song)

    s = sub.add_parser("lyrics", help="idea -> lyrics + caption only (no GPU); edit the file, then pass it to 'song --lyrics-file'")
    common(s)
    s.set_defaults(fn=cmd_lyrics)

    s = sub.add_parser("check", help="find the lyrics LLM (Azure OpenAI) and test it with a tiny call")
    s.set_defaults(fn=cmd_check)

    s = sub.add_parser("fetch", help="download one blob from the private Storage account")
    s.add_argument("blob")
    s.add_argument("-o", "--out", default="")
    s.set_defaults(fn=cmd_fetch)
    return p


def main(argv=None):
    p = build_parser()
    a = p.parse_args(argv)
    if getattr(a, "request", ""):
        with open(a.request, encoding="utf-8-sig") as f:
            for k, v in json.load(f).items():
                if hasattr(a, k) and v not in (None, ""):
                    setattr(a, k, v)
    for k, default in (("count", 1), ("model", "turbo"), ("no_lm", False), ("bpm", 0), ("lossless", False), ("lyrics_only", False),
                       ("open", False), ("seed", None)):
        if not hasattr(a, k):
            setattr(a, k, default)
    try:
        a.fn(a)
    except AzError as e:
        die(str(e))
    except KeyboardInterrupt:
        die("interrupted (a running Azure job keeps running; check: az containerapp job execution list)", 130)


if __name__ == "__main__":
    main()
