"""Offline test of the idempotent create/refund flow (no Azure needed). Run:  python -X utf8 tests/test_api_flow.py"""
import itertools
import json
import os
import sys
import time
import types

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "api"))
os.environ.update(INVITE_CODES="testcode-123456:20", GEN_JOB="job", MAX_CONCURRENT="50", STORAGE_ACCOUNT="x", AI_ENDPOINT="e", AI_MODEL="m",
                  SUBSCRIPTION_ID="s", RESOURCE_GROUP="r")
from azure.core import MatchConditions
from azure.core.exceptions import ResourceExistsError, ResourceModifiedError, ResourceNotFoundError
import azure.functions as func
import function_app as fa


class FakeContainer:
    def __init__(self):
        self.blobs, self.ver = {}, itertools.count(1)

    def download_blob(self, name):
        if name not in self.blobs:
            raise ResourceNotFoundError("nf")
        data, etag = self.blobs[name]
        return types.SimpleNamespace(readall=lambda: data, properties=types.SimpleNamespace(etag=etag))

    def upload_blob(self, name, data, overwrite=False, etag=None, match_condition=None):
        if name in self.blobs and not overwrite:
            raise ResourceExistsError("exists")
        if etag is not None and self.blobs.get(name, (None, None))[1] != etag:
            raise ResourceModifiedError("changed")
        self.blobs[name] = (data, f"e{next(self.ver)}")

    def get_blob_client(self, name):
        def props():
            if name not in self.blobs:
                raise ResourceNotFoundError("nf")
            return types.SimpleNamespace(size=len(self.blobs[name][0]))

        def dl(offset=0, length=None):
            data = self.blobs[name][0]
            return types.SimpleNamespace(readall=lambda: data[offset:offset + length])
        return types.SimpleNamespace(upload_blob=lambda data, overwrite=False, etag=None, match_condition=None:
                                     self.upload_blob(name, data, overwrite, etag, match_condition),
                                     get_blob_properties=props, download_blob=dl)

    def delete_blob(self, name):
        self.blobs.pop(name, None)


store = FakeContainer()
fa.container = lambda: store
jobs = []
fa.running_executions = lambda job: 0
fa.token = lambda scope: "t"
fa.briefmod.make_brief = lambda *a, **k: {"title": "T", "caption": "c", "lyrics": "l", "bpm": 90}


def fake_start(job, song_id, req, brief):
    jobs.append(song_id)
    return f"exec-{len(jobs)}"


fa.start_job = fake_start


def post(body):
    req = func.HttpRequest("POST", "/api/songs", body=json.dumps(body).encode(), headers={"X-Forwarded-For": "1.2.3.4"})
    res = fa.create_song._function.get_user_function()(req)
    return res.status_code, json.loads(res.get_body())


def get_status(song_id):
    req = func.HttpRequest("GET", f"/api/songs/{song_id}", body=b"", route_params={"song_id": song_id})
    res = fa.song_status._function.get_user_function()(req)
    return res.status_code, json.loads(res.get_body())


def used():
    return json.loads(store.download_blob(fa.quota_blob("testcode-123456")).readall())["used"]


body = {"code": "testcode-123456", "idea": "a song about rain", "genre": "pop", "moods": [], "vocal": "female", "language": "en",
        "duration": 120, "request_id": "a" * 32}

# 1. normal start, then the same request again: same song, one charge, one job
st, a = post(body)
assert st == 202 and used() == 2 and len(jobs) == 1, (st, a)
st, b = post(body)
assert st == 202 and b["id"] == a["id"] and b.get("duplicate") and used() == 2 and len(jobs) == 1, (st, b)
print("ok retry after success: same id, charged once, one job")

# 2. a different request id is a different song
st, c = post({**body, "request_id": "b" * 32})
assert st == 202 and c["id"] != a["id"] and used() == 4 and len(jobs) == 2
print("ok new request id -> new song")

# 3. crash after the points were taken and the brief saved, before the job started: retry resumes without a second charge or a second brief
crash_body = {**body, "request_id": "c" * 32, "duration": 60}
fa.start_job = lambda *a, **k: (_ for _ in ()).throw(KeyboardInterrupt())      # simulates the process dying (not an Exception)
try:
    post(crash_body)
except KeyboardInterrupt:
    pass
fa.start_job = fake_start
sid = fa.song_id_for("testcode-123456", "c" * 32)
assert used() == 5 and json.loads(store.download_blob(f"web/{sid}/meta.json").readall())["state"] == "starting"
st, d = post(crash_body)                                   # immediately: the dead attempt is still inside its lease
assert st == 202 and d.get("duplicate") and len(jobs) == 2, (st, d)
meta = json.loads(store.download_blob(f"web/{sid}/meta.json").readall())
meta["attempt"] -= fa.LEASE_SECONDS + 1                     # lease expired
fa.put_json(f"web/{sid}/meta.json", meta)
calls = []
fa.briefmod.make_brief = lambda *a, **k: calls.append(1)
st, d = post(crash_body)
assert st == 202 and len(jobs) == 3 and used() == 5 and not calls, (st, d, used(), calls)
print("ok crash mid-start: retry takes over, no double charge, brief reused")

# 4. start failure refunds and clears the record so a retry begins cleanly
fa.briefmod.make_brief = lambda *a, **k: {"title": "T", "caption": "c", "lyrics": "l"}
fa.start_job = lambda *a, **k: (_ for _ in ()).throw(fa.ApiError(502, "boom"))
before = used()
st, e = post({**body, "request_id": "d" * 32, "duration": 60})
assert st == 502 and used() == before, (st, e, used(), before)
fa.start_job = fake_start
print("ok start failure refunded")

# 5. refund is idempotent and happens when the status endpoint sees a failed song
store.upload_blob(f"web/{a['id']}/status.json", json.dumps({"state": "failed"}).encode(), overwrite=True)
before = used()
for _ in range(3):
    st, s = get_status(a["id"])
    assert s["state"] == "failed"
assert used() == before - 2, (before, used())
print("ok failed song refunded exactly once")

# 6. estimates: fallback formula first, then the median of real finished songs
assert fa.expected_for(180)[0] == fa.default_expected(180) and fa.expected_for(180)[2] == 0
for t in (900, 1000, 800):
    fa.record_stats(180, t, t - 420)
assert fa.expected_for(180) == (900, 480, 3), fa.expected_for(180)
for t in range(20):
    fa.record_stats(60, 500 + t, None)
assert len(fa.stats_for(60)[0]) == 10                        # keeps only the last 10
print("ok estimates learn from real songs")
# 7. audio format: validated, defaults to mp3, served with the right type and byte ranges
assert fa.parse_request({**body, "format": "wav"})["format"] == "wav" and fa.parse_request(body)["format"] == "mp3"
try:
    fa.parse_request({**body, "format": "ogg"})
    raise SystemExit("ogg should be rejected")
except fa.ApiError as e:
    assert e.status == 400


def audio(song_id, rng=None):
    req = func.HttpRequest("GET", f"/api/songs/{song_id}/audio", body=b"", route_params={"song_id": song_id}, headers={"Range": rng} if rng else {})
    res = fa.song_audio._function.get_user_function()(req)
    return res.status_code, res.mimetype, res.get_body()


st, wsong = post({**body, "request_id": "e" * 32, "format": "wav"})
assert st == 202 and json.loads(store.download_blob(f"web/{wsong['id']}/meta.json").readall())["format"] == "wav"
store.upload_blob(f"web/{wsong['id']}/song.wav", bytes(range(100)), overwrite=True)
st, mime, data = audio(wsong["id"])
assert (st, mime, len(data)) == (200, "audio/wav", 100), (st, mime, len(data))
st, mime, data = audio(wsong["id"], "bytes=10-19")
assert (st, len(data), data[0]) == (206, 10, 10)
st, mime, data = audio(wsong["id"], "bytes=-5")
assert (st, list(data)) == (206, [95, 96, 97, 98, 99])
store.upload_blob(f"web/{a['id']}/song.mp3", b"x" * 50, overwrite=True)
assert audio(a["id"])[:2] == (200, "audio/mpeg")
assert fa.parse_request({**body, "format": "flac"})["format"] == "flac"
st, fsong = post({**body, "request_id": "f" * 32, "format": "flac"})
store.upload_blob(f"web/{fsong['id']}/song.flac", b"fLaC" + bytes(10), overwrite=True)
assert audio(fsong["id"])[:2] == (200, "audio/flac")
print("ok wav/flac/mp3 format, content type, byte ranges")
print("ALL OK")
