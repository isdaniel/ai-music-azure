"""Daily music generation job. Config via env vars:
MODE=instrumental|vocal, PROMPT, LYRICS (vocal; use literal \n for newlines), DURATION_SEC, SEED,
INFER_STEPS, VOCAL_DTYPE, STORAGE_ACCOUNT, CONTAINER, AZURE_CLIENT_ID
Returns WAV bytes from each generator; uploaded to Blob via Managed Identity.
"""
import io, os, datetime

MODE = os.getenv("MODE", "instrumental")
PROMPT = os.getenv("PROMPT", "80s city pop, warm synths, summer night, 110 BPM")
DURATION = int(os.getenv("DURATION_SEC", "20"))

DEFAULT_LYRICS = """[verse]
Wake up the thunder, we rise with the sun
Chains on the ground, now we are done

[chorus]
Sing it out loud, we are alive
Hearts on fire, we will survive
"""


def gen_instrumental(prompt, seconds):
    # NOTE: MusicGen weights are CC-BY-NC (non-commercial). Test only.
    import scipy.io.wavfile as wavfile
    from transformers import AutoProcessor, MusicgenForConditionalGeneration
    proc = AutoProcessor.from_pretrained("facebook/musicgen-small")
    model = MusicgenForConditionalGeneration.from_pretrained("facebook/musicgen-small").to("cuda")
    inputs = proc(text=[prompt], padding=True, return_tensors="pt").to("cuda")
    audio = model.generate(**inputs, do_sample=True, max_new_tokens=int(seconds * 50))
    buf = io.BytesIO()
    wavfile.write(buf, model.config.audio_encoder.sampling_rate, audio[0, 0].cpu().numpy())
    return buf.getvalue()


def gen_vocal(prompt, seconds):
    """Singing voice + lyrics with ACE-Step (Apache-2.0). `prompt` = style tags, LYRICS = lyrics with [verse]/[chorus] tags."""
    from acestep.pipeline_ace_step import ACEStepPipeline
    lyrics = os.getenv("LYRICS", "").replace("\n", "\n").strip() or DEFAULT_LYRICS
    pipe = ACEStepPipeline(
        dtype=os.getenv("VOCAL_DTYPE", "bfloat16"),
        torch_compile=False,
        cpu_offload=True,        # keeps VRAM ~8GB so it fits a T4
        overlapped_decode=True,
    )
    out = "/tmp/vocal.wav"
    pipe(
        format="wav",
        audio_duration=float(seconds),
        prompt=prompt,
        lyrics=lyrics,
        infer_step=int(os.getenv("INFER_STEPS", "60")),
        guidance_scale=15.0,
        scheduler_type="euler",
        cfg_type="apg",
        omega_scale=10.0,
        manual_seeds=[int(os.getenv("SEED", "42"))],
        save_path=out,
    )
    with open(out, "rb") as f:
        return f.read()


def main():
    from azure.identity import ManagedIdentityCredential
    from azure.storage.blob import BlobServiceClient
    fn = {"instrumental": gen_instrumental, "vocal": gen_vocal}[MODE]
    wav = fn(PROMPT, DURATION)
    name = f"{datetime.date.today():%Y-%m-%d}/{MODE}-{datetime.datetime.utcnow():%H%M%S}.wav"
    cred = ManagedIdentityCredential(client_id=os.environ["AZURE_CLIENT_ID"])
    svc = BlobServiceClient(f"https://{os.environ['STORAGE_ACCOUNT']}.blob.core.windows.net", credential=cred)
    svc.get_blob_client(os.getenv("CONTAINER", "songs"), name).upload_blob(wav)
    print("uploaded", name, len(wav), "bytes")


if __name__ == "__main__":
    main()
