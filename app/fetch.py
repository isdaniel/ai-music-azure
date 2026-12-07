"""One-off helper: read a blob through the private network and print it as base64 lines to stdout (Storage has no public
access, and the job log is the only channel back to the client).

The blob is printed byte for byte (mp3, wav, ...): the generator already writes 16-bit PCM WAV, so no conversion is needed
and no numpy/scipy either.
Protocol: "B64BEGIN <sha256-of-bytes> <base64-length>", then numbered "B64:<index>:<chunk>" lines, then "B64END".
"""
import base64, hashlib, os, sys
from azure.identity import ManagedIdentityCredential
from azure.storage.blob import BlobServiceClient

name = sys.argv[1]
cred = ManagedIdentityCredential(client_id=os.environ["AZURE_CLIENT_ID"])
svc = BlobServiceClient(f"https://{os.environ['STORAGE_ACCOUNT']}.blob.core.windows.net", credential=cred)
out = svc.get_blob_client(os.getenv("CONTAINER", "songs"), name).download_blob().readall()

b64 = base64.b64encode(out).decode()
print("B64BEGIN", hashlib.sha256(out).hexdigest(), len(b64), flush=True)
for i in range(0, len(b64), 3000):
    print("B64:%05d:%s" % (i // 3000, b64[i:i + 3000]))
print("B64END", flush=True)
