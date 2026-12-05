"""One-off helper: read a blob through the private network and print it as base64 lines to stdout (Storage has no public
access, and the job log is the only channel back to the client).

  *.wav  -> normalised to 16-bit PCM WAV (legacy behaviour)
  other  -> (mp3, flac, ...) printed byte-for-byte, no conversion
Protocol: "B64BEGIN <sha256-of-bytes> <base64-length>", then numbered "B64:<index>:<chunk>" lines, then "B64END".
"""
import base64, hashlib, io, os, sys
from azure.identity import ManagedIdentityCredential
from azure.storage.blob import BlobServiceClient

name = sys.argv[1]
cred = ManagedIdentityCredential(client_id=os.environ["AZURE_CLIENT_ID"])
svc = BlobServiceClient(f"https://{os.environ['STORAGE_ACCOUNT']}.blob.core.windows.net", credential=cred)
raw = svc.get_blob_client(os.getenv("CONTAINER", "songs"), name).download_blob().readall()

if name.lower().endswith(".wav"):
    import numpy as np
    import scipy.io.wavfile as wavfile
    rate, data = wavfile.read(io.BytesIO(raw))
    if data.dtype != np.int16:
        data = (np.clip(data, -1, 1) * 32767).astype(np.int16)
    buf = io.BytesIO(); wavfile.write(buf, rate, data)
    out = buf.getvalue()
else:
    out = raw

b64 = base64.b64encode(out).decode()
print("B64BEGIN", hashlib.sha256(out).hexdigest(), len(b64), flush=True)
for i in range(0, len(b64), 3000):
    print("B64:%05d:%s" % (i // 3000, b64[i:i + 3000]))
print("B64END", flush=True)
