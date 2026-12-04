"""Rebuild a WAV from fetch-job log rows (JSON) and verify SHA256. Usage: assemble_wav.py rows.json out.wav
Exit 0 = complete & verified, 2 = incomplete (logs still ingesting), 3 = checksum mismatch."""
import base64, hashlib, json, re, sys
rows = [r["Log_s"] for r in json.load(open(sys.argv[1], encoding="utf-8"))]
hdr = [r for r in rows if r.startswith("B64BEGIN")]
chunks = {}
for r in rows:
    m = re.match(r"B64:(\d{5}):(.*)", r)
    if m: chunks[int(m[1])] = m[2]
if not hdr:
    print("waiting: header not in logs yet"); sys.exit(2)
_, sha, n = hdr[0].split()[:3]
need = -(-int(n) // 3000)
if len(chunks) != need:
    print(f"waiting: {len(chunks)}/{need} chunks"); sys.exit(2)
raw = base64.b64decode("".join(chunks[i] for i in range(need)))
if hashlib.sha256(raw).hexdigest() != sha:
    print("checksum mismatch"); sys.exit(3)
open(sys.argv[2], "wb").write(raw)
print(f"saved {sys.argv[2]} ({len(raw)} bytes, sha256 ok)")
