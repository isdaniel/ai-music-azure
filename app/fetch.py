"""One-off helper: read a blob via private network, print 16-bit WAV as base64 lines to stdout (test-only retrieval)."""
import base64, hashlib, io, os, sys
import numpy as np
import scipy.io.wavfile as wavfile
from azure.identity import ManagedIdentityCredential
from azure.storage.blob import BlobServiceClient

cred = ManagedIdentityCredential(client_id=os.environ["AZURE_CLIENT_ID"])
svc = BlobServiceClient(f"https://{os.environ['STORAGE_ACCOUNT']}.blob.core.windows.net", credential=cred)
raw = svc.get_blob_client(os.getenv("CONTAINER", "songs"), sys.argv[1]).download_blob().readall()
rate, data = wavfile.read(io.BytesIO(raw))
if data.dtype != np.int16:
    data = (np.clip(data, -1, 1) * 32767).astype(np.int16)
buf = io.BytesIO(); wavfile.write(buf, rate, data)
b64 = base64.b64encode(buf.getvalue()).decode()
print("B64BEGIN", hashlib.sha256(buf.getvalue()).hexdigest(), len(b64), flush=True)
for i in range(0, len(b64), 3000):
    print("B64:%05d:%s" % (i // 3000, b64[i:i + 3000]))
print("B64END", flush=True)
