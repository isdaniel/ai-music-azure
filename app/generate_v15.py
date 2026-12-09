"""ACE-Step v1.5 song generator (runs inside the GPU Container Apps job).

Generates one or more songs and uploads them to Blob Storage with the job's Managed Identity. For every song it prints a
machine-readable line that the client scripts parse:   SONG_DONE {"tag":..., "seed":..., "mp3":"<blob>", "wav":"<blob>", ...}

Environment variables
  PROMPT / LYRICS    caption (style description) and lyrics. Plain text (literal \\n = newline) or "b64:<base64 of UTF-8>"
                     (the client always uses b64: so quotes, '&', '%', CJK text survive Windows cmd.exe quoting)
  DURATION_SEC       default 60            V15_SEEDS     "42,43" (one song per seed) or SEED (single)
  V15_VARIANTS       default "turbo_lm"; comma list of:
                       turbo_lm   DiT turbo (8 steps) + 5Hz LM planner (LM expands the caption, infers BPM/key, writes audio codes)
                       sft_lm     DiT sft (50 steps, CFG) + LM
                       turbo_pure / sft_pure   NO LM at all: the DiT gets exactly our caption / lyrics / BPM
                       turbo_nolm / sft_nolm   LM first stage still rewrites caption + infers BPM (kept for A/B tests)
  BPM                optional int          V15_LANG      vocal language code, default "en" ("unknown" = auto-detect)
  V15_INSTRUMENTAL   "1" = no vocals       V15_MP3       "1" (default) also upload a 192 kbps MP3 (small => fast download)
  V15_WAV            "1" (default) upload the lossless WAV; "0" = MP3 only (the web API uses this: a 4-minute WAV is ~46 MB)
  V15_PARTS          "1" (default) for songs > 90 s also upload 60 s WAV parts (lossless download is capped by log size)
  V15_LM_MODEL       default acestep-5Hz-lm-1.7B           V15_LM_BACKEND default "pt" (T4 has no flash-attn -> avoid vllm)
  V15_QUANT          "" (default) | int8_weight_only       V15_DTYPE      "float32" (default) | "auto"
                     T4/Turing (compute capability < 8) gets float16 from ACE-Step, which overflows to NaN latents (upstream
                     issues #924/#927; the ACESTEP_DTYPE hint in the error text is NOT read by the code). "float32" converts
                     DiT / text encoder / VAE after init to avoid that.
  OUT_PREFIX         web mode: also write <prefix>/song.mp3 + <prefix>/status.json ({"state":"done"|"failed"}) so the web API
                     can find the result without reading logs
  STORAGE_ACCOUNT, CONTAINER, AZURE_CLIENT_ID
"""
import base64, datetime, gc, io, json, os, signal, socket, subprocess, sys, threading, time, traceback

import numpy as np
import torch
import scipy.io.wavfile as wavfile


def env_text(name, default=""):
    v = os.getenv(name, default) or ""
    if v.startswith("b64:"):
        v = base64.b64decode(v[4:]).decode("utf-8")
    else:
        v = v.replace("\\n", "\n")
    return v.strip()


PROMPT = env_text("PROMPT", "soft, gentle, calm, mellow, acoustic guitar, piano, soft male vocal, ballad, slow tempo")
LYRICS = env_text("LYRICS")
DURATION = float(os.getenv("DURATION_SEC", "60"))
SEED = int(os.getenv("SEED", "42"))
BPM = int(os.environ["BPM"]) if os.getenv("BPM") else None
LANG = os.getenv("V15_LANG") or "en"
INSTRUMENTAL = os.getenv("V15_INSTRUMENTAL", "0") == "1"
MAKE_MP3 = os.getenv("V15_MP3", "1") == "1"
MAKE_PARTS = os.getenv("V15_PARTS", "1") == "1"
MAKE_FLAC = os.getenv("V15_FLAC", "0") == "1"
MAKE_WAV = os.getenv("V15_WAV", "1") == "1" or not (MAKE_MP3 or MAKE_FLAC)
LM_MODEL = os.getenv("V15_LM_MODEL", "acestep-5Hz-lm-1.7B")
LM_BACKEND = os.getenv("V15_LM_BACKEND", "pt")
QUANT = os.getenv("V15_QUANT") or None
DTYPE = os.getenv("V15_DTYPE", "float32")
VARIANTS = [v.strip() for v in os.getenv("V15_VARIANTS", "turbo_lm").split(",") if v.strip()]
OUT_PREFIX = (os.getenv("OUT_PREFIX") or "").strip("/")
SEEDS = [int(x) for x in os.getenv("V15_SEEDS", "").split(",") if x.strip()] or [SEED]

# turbo: guidance is baked into distillation (ignored), shift=3.0 recommended; sft/base use CFG ~7 and default shift 1.0
# cot=True (default) lets the LM rewrite the caption and infer BPM/key/language even when thinking=False ("nolm" is NOT LM-free!).
# The *_pure variants switch every LM step off, so the DiT receives exactly the caption/lyrics/BPM we pass.
CONFIGS = {
    "turbo_nolm":  dict(dit="acestep-v15-turbo", thinking=False, steps=8, guidance=7.0, shift=3.0),
    "turbo_lm":    dict(dit="acestep-v15-turbo", thinking=True,  steps=8, guidance=7.0, shift=3.0),
    "sft_nolm":    dict(dit="acestep-v15-sft",   thinking=False, steps=50, guidance=7.0, shift=1.0),
    "sft_lm":      dict(dit="acestep-v15-sft",   thinking=True,  steps=50, guidance=7.0, shift=1.0),
    "turbo_pure":  dict(dit="acestep-v15-turbo", thinking=False, steps=8, guidance=7.0, shift=3.0, cot=False),
    "sft_pure":    dict(dit="acestep-v15-sft",   thinking=False, steps=50, guidance=7.0, shift=1.0, cot=False),
}


def log(*a):
    print(*a, flush=True)


def upload(name, data):
    from azure.identity import ManagedIdentityCredential
    from azure.storage.blob import BlobServiceClient
    cred = ManagedIdentityCredential(client_id=os.environ["AZURE_CLIENT_ID"])
    svc = BlobServiceClient(f"https://{os.environ['STORAGE_ACCOUNT']}.blob.core.windows.net", credential=cred)
    svc.get_blob_client(os.getenv("CONTAINER", "songs"), name).upload_blob(data, overwrite=True)


def to_pcm16(tensor):
    x = tensor.detach().cpu().float().numpy()          # [channels, samples]
    return (np.clip(x.T, -1.0, 1.0) * 32767.0).astype(np.int16)


def pcm_to_wav(pcm, sr):
    buf = io.BytesIO()
    wavfile.write(buf, sr, pcm)
    return buf.getvalue()


def pcm_to_mp3(pcm, sr, kbps=192):
    """Encode with ffmpeg (installed in the image). A 4-minute song is ~5.5 MB as MP3 vs 46 MB as WAV."""
    p = subprocess.run(
        ["ffmpeg", "-loglevel", "error", "-y", "-f", "s16le", "-ar", str(sr), "-ac", str(pcm.shape[1]), "-i", "pipe:0",
         "-codec:a", "libmp3lame", "-b:a", f"{kbps}k", "-f", "mp3", "pipe:1"],
        input=pcm.tobytes(), capture_output=True, timeout=900)
    if p.returncode != 0 or not p.stdout:
        raise RuntimeError("ffmpeg mp3 encode failed: " + p.stderr.decode("utf-8", "replace")[:400])
    return p.stdout


def pcm_to_flac(pcm, sr):
    """Lossless like WAV but roughly a third of the size. Written to a FILE, not a pipe: ffmpeg can only fill in the total length
    (STREAMINFO) in a seekable output; piped FLAC reports a garbage duration and breaks seeking/duration display."""
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        out = os.path.join(d, "song.flac")
        p = subprocess.run(
            ["ffmpeg", "-loglevel", "error", "-y", "-f", "s16le", "-ar", str(sr), "-ac", str(pcm.shape[1]), "-i", "pipe:0",
             "-codec:a", "flac", out],
            input=pcm.tobytes(), capture_output=True, timeout=900)
        if p.returncode != 0 or not os.path.exists(out):
            raise RuntimeError("ffmpeg flac encode failed: " + p.stderr.decode("utf-8", "replace")[:400])
        with open(out, "rb") as f:
            return f.read()


def mem_report(tag):
    """GPU / host peak memory since the last reset (answers 'does it fit?' with numbers, not just pass/fail)."""
    try:
        import resource
        host = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024 / 1024   # KB -> GB (Linux)
    except Exception:
        host = float("nan")
    if torch.cuda.is_available():
        total = torch.cuda.get_device_properties(0).total_memory / 1e9
        log(f"MEM[{tag}] gpu_peak_allocated={torch.cuda.max_memory_allocated()/1e9:.2f}GB "
            f"gpu_peak_reserved={torch.cuda.max_memory_reserved()/1e9:.2f}GB gpu_total={total:.2f}GB host_peak_rss={host:.2f}GB")


def force_float32(h):
    """Convert an initialized AceStepHandler to float32 (pre-Ampere GPUs overflow in float16 -> NaN latents)."""
    h.dtype = torch.float32
    for attr in ("model", "vae", "text_encoder"):
        m = getattr(h, attr, None)
        if m is not None:
            setattr(h, attr, m.float())
    if getattr(h, "silence_latent", None) is not None:
        h.silence_latent = h.silence_latent.float()
    h._get_vae_dtype = lambda device=None: torch.float32   # VAE decode dtype is otherwise chosen by GPU capability


def describe(h):
    out = {}
    for attr in ("model", "vae", "text_encoder"):
        m = getattr(h, attr, None)
        try:
            p = next(m.parameters()); out[attr] = f"{p.dtype}@{p.device}"
        except Exception:
            out[attr] = "n/a"
    out["handler.dtype"] = str(getattr(h, "dtype", None))
    out["attn"] = str(getattr(getattr(getattr(h, "model", None), "config", None), "_attn_implementation", None))
    return out


FINISHED = threading.Event()      # set right before the final status.json is written


def progress(stage):
    """Tell the web API where this job is (loading models / generating) so it can show real progress. Never fails the job."""
    if OUT_PREFIX:
        try:
            upload(f"{OUT_PREFIX}/progress.json", json.dumps({"stage": stage, "ts": time.time()}))
        except Exception as e:
            log(f"progress({stage}) not written: {e!r}")


def install_sigterm_guard():
    """When the platform stops this replica (scale-in, deploy, node maintenance) it sends SIGTERM and kills us ~30 s later.
    The main thread is usually inside a long GPU call, so a normal Python signal handler would not run in time. Instead the C-level
    handler writes a byte to a socket (set_wakeup_fd) and a watcher thread reacts at once: it records state=failed so the API can
    refund the points immediately, then exits."""
    if not OUT_PREFIX:
        return
    rd, wr = socket.socketpair()
    wr.setblocking(False)
    signal.set_wakeup_fd(wr.fileno())
    signal.signal(signal.SIGTERM, lambda *_: None)          # a Python-level handler must exist for the wakeup fd to be used

    def watch():
        while True:
            data = rd.recv(16)
            if signal.SIGTERM in data and not FINISHED.is_set():
                FINISHED.set()
                log("SIGTERM received: marking the song as failed")
                try:
                    upload(f"{OUT_PREFIX}/status.json", json.dumps({"state": "failed", "reason": "terminated"}))
                except Exception as e:
                    log(f"could not write status on SIGTERM: {e!r}")
                os._exit(143)
    threading.Thread(target=watch, daemon=True).start()


def main():
    install_sigterm_guard()
    progress("loading")
    from acestep.handler import AceStepHandler
    from acestep.llm_inference import LLMHandler
    from acestep.inference import GenerationParams, GenerationConfig, generate_music
    from acestep.model_downloader import ensure_main_model, ensure_dit_model, ensure_lm_model, get_checkpoints_dir, get_project_root

    unknown = [v for v in VARIANTS if v not in CONFIGS]
    if unknown:
        raise SystemExit(f"unknown variants: {unknown}; choose from {list(CONFIGS)}")

    root = str(get_project_root())
    ckpt = get_checkpoints_dir()
    lyrics = "[Instrumental]" if INSTRUMENTAL else LYRICS
    log(f"cuda={torch.cuda.is_available()} device={torch.cuda.get_device_name(0) if torch.cuda.is_available() else '-'} "
        f"capability={torch.cuda.get_device_capability(0) if torch.cuda.is_available() else '-'}")
    log(f"caption_chars={len(PROMPT)} lyrics_chars={len(lyrics)} instrumental={INSTRUMENTAL} lang={LANG} bpm={BPM} "
        f"duration={DURATION}s seeds={SEEDS} variants={VARIANTS} lm={LM_MODEL}/{LM_BACKEND} quant={QUANT}")
    if not INSTRUMENTAL and not lyrics:
        log("WARNING: vocal song requested but lyrics are empty - the model will improvise")

    t0 = time.time()
    ok, msg = ensure_main_model(prefer_source="huggingface"); log("main model:", ok, msg)
    if not ok: raise SystemExit("main model download failed")
    for dit in sorted({CONFIGS[v]["dit"] for v in VARIANTS} - {"acestep-v15-turbo"}):
        ok, msg = ensure_dit_model(dit, prefer_source="huggingface"); log(f"{dit}:", ok, msg)
        if not ok: raise SystemExit(f"{dit} download failed")
    needs_lm = any(CONFIGS[v]["thinking"] or CONFIGS[v].get("cot", True) for v in VARIANTS)
    if needs_lm:
        ok, msg = ensure_lm_model(LM_MODEL, prefer_source="huggingface"); log("lm model:", ok, msg)
        if not ok: raise SystemExit("LM download failed")
    log(f"downloads ready in {time.time()-t0:.0f}s (LM needed: {needs_lm})")

    llm = LLMHandler()
    if needs_lm:
        status, ok = llm.initialize(checkpoint_dir=str(ckpt), lm_model_path=LM_MODEL, backend=LM_BACKEND, device="cuda", offload_to_cpu=True)
        log("LM init:", ok, status[:300] if isinstance(status, str) else status)
        if not ok: raise SystemExit("LM init failed")

    date = f"{datetime.date.today():%Y-%m-%d}"
    run = f"{datetime.datetime.utcnow():%H%M%S}"
    results, current_dit, dit_handler = [], None, None
    for label in VARIANTS:
        cfg = CONFIGS[label]
        if cfg["dit"] != current_dit:
            try:
                dit_handler = None; gc.collect(); torch.cuda.empty_cache()
                dit_handler = AceStepHandler()
                status, ok = dit_handler.initialize_service(
                    project_root=root, config_path=cfg["dit"], device="cuda",
                    offload_to_cpu=True, offload_dit_to_cpu=False, quantization=QUANT, compile_model=False,
                    prefer_source="huggingface")
                log(f"DiT init {cfg['dit']}:", ok, (status or "")[:400])
                if not ok: raise RuntimeError("DiT init failed")
                log("before dtype fix:", describe(dit_handler))
                if DTYPE == "float32":
                    force_float32(dit_handler)
                    log("after  dtype fix:", describe(dit_handler))
                current_dit = cfg["dit"]
            except Exception as e:
                log(f"DIT_INIT_FAILED {label}: {e!r}"); traceback.print_exc(); sys.stdout.flush()
                gc.collect(); torch.cuda.empty_cache()
                continue
        for seed in SEEDS:
            tag = f"{label}_s{seed}"
            t1 = time.time()
            progress("generating")
            try:
                cot = cfg.get("cot", True)
                params = GenerationParams(
                    task_type="text2music", caption=PROMPT, lyrics=lyrics, instrumental=INSTRUMENTAL, vocal_language=LANG,
                    bpm=BPM, duration=DURATION, inference_steps=cfg["steps"], guidance_scale=cfg["guidance"], shift=cfg["shift"],
                    seed=seed, thinking=cfg["thinking"],
                    use_cot_metas=cot, use_cot_caption=cot, use_cot_language=cot)
                config = GenerationConfig(batch_size=1, use_random_seed=False, seeds=[seed], audio_format="wav")
                out_dir = f"/tmp/out_{tag}"; os.makedirs(out_dir, exist_ok=True)
                torch.cuda.reset_peak_memory_stats()
                res = generate_music(dit_handler, llm, params, config, save_dir=out_dir)
                mem_report(tag)
                if not res.success:
                    raise RuntimeError(f"generation failed: {res.error}")
                a = res.audios[0]
                sr = int(a.get("sample_rate", 48000))
                pcm = to_pcm16(a["tensor"])
                seconds = pcm.shape[0] / sr
                base = f"{date}/song-{run}-{tag}"
                item = {"tag": tag, "variant": label, "seed": seed, "seconds": round(seconds, 1), "sr": sr, "wav": base + ".wav",
                        "mp3": None, "parts": []}
                if MAKE_WAV:
                    wav = pcm_to_wav(pcm, sr)
                    if OUT_PREFIX:                              # web mode: one lossless file for the customer, no dated copy
                        item["wav"] = f"{OUT_PREFIX}/song.wav"
                    upload(item["wav"], wav)
                    log(f"uploaded {item['wav']} {len(wav)} bytes")
                else:
                    item["wav"] = None
                if MAKE_FLAC:
                    flac = pcm_to_flac(pcm, sr)                 # no try/except: if the customer asked for FLAC, a failure must fail the job
                    item["flac"] = f"{OUT_PREFIX}/song.flac" if OUT_PREFIX else base + ".flac"
                    upload(item["flac"], flac)
                    log(f"uploaded {item['flac']} {len(flac)} bytes")
                if MAKE_MP3:
                    try:
                        mp3 = pcm_to_mp3(pcm, sr)
                        item["mp3"] = base + ".mp3"
                        upload(item["mp3"], mp3)
                        if OUT_PREFIX:
                            upload(f"{OUT_PREFIX}/song.mp3", mp3)
                        log(f"uploaded {item['mp3']} {len(mp3)} bytes")
                    except Exception as e:                      # never lose the song because of the mp3 step
                        log(f"MP3_FAILED {tag}: {e!r}")
                if MAKE_PARTS and MAKE_WAV and seconds > 90:
                    seg = sr * 60
                    for i, k in enumerate(range(0, pcm.shape[0], seg), start=1):
                        part = f"{base}-part{i}.wav"
                        upload(part, pcm_to_wav(pcm[k:k + seg], sr))
                        item["parts"].append(part)
                    log(f"uploaded {len(item['parts'])} wav parts")
                meta = {k: v for k, v in (res.extra_outputs or {}).items() if k in ("lm_metadata", "time_costs")}
                lm = meta.get("lm_metadata") or {}
                item.update({"bpm": lm.get("bpm") or BPM, "key": lm.get("keyscale"), "gen_seconds": round(time.time() - t1)})
                log(f"META[{tag}] " + json.dumps(meta, default=str, ensure_ascii=True)[:1500])
                log("SONG_DONE " + json.dumps(item, ensure_ascii=True))
                results.append(item)
            except Exception as e:  # keep going: one failing song must not lose the others
                log(f"VARIANT_FAILED {tag}: {e!r}")
                mem_report(f"{tag}@fail")
                traceback.print_exc(); sys.stdout.flush()
                gc.collect(); torch.cuda.empty_cache()
    log("SUMMARY " + json.dumps([r["tag"] for r in results]))
    if OUT_PREFIX:
        FINISHED.set()
        ok = bool(results and (results[0].get("mp3") or results[0].get("wav") or results[0].get("flac")))   # whichever format the customer asked for
        upload(f"{OUT_PREFIX}/status.json", json.dumps(
            {"state": "done" if ok else "failed", "seconds": results[0]["seconds"] if results else None,
             "bpm": results[0].get("bpm") if results else None, "gen_seconds": results[0].get("gen_seconds") if results else None}))
    if not results:
        sys.exit(1)


if __name__ == "__main__":
    main()
