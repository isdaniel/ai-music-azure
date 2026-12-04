"""ACE-Step v1.5 A/B runner. Runs several model/config variants with the SAME caption, lyrics and seed,
uploads each result (16-bit stereo WAV) to Blob Storage via Managed Identity.

Env vars:
  PROMPT            caption (style description)            LYRICS        lyrics (use literal \\n for newlines)
  DURATION_SEC      default 60                              SEED          default 42
  V15_VARIANTS      comma list, default "turbo_nolm,turbo_lm,sft_nolm"
                      turbo_nolm : DiT turbo, 8 steps, no LM  (closest to "just the model", no caption rewriting)
                      turbo_lm   : DiT turbo + 5Hz LM planner (LM may expand caption / infer BPM, key, ...)
                      sft_nolm   : DiT sft, 50 steps + CFG, no LM
                      sft_lm     : DiT sft + LM
                      turbo_pure / sft_pure : NO LM at all (use_cot_* off): the DiT gets exactly our caption/lyrics/BPM.
                      NOTE: the *_nolm variants still run the LM's first stage (caption rewrite + BPM/key inference).
  V15_SEEDS         comma list, e.g. "42,43,44": run every variant once per seed (default: just SEED)
  V15_LM_MODEL      default acestep-5Hz-lm-1.7B             V15_LM_BACKEND  default "pt" (T4 has no flash-attn -> avoid vllm)
  V15_QUANT         "" (default, none) | int8_weight_only    BPM           optional int
  V15_DTYPE         "float32" (default) | "auto". T4/Turing (compute capability < 8) gets float16 from ACE-Step, which
                    overflows to NaN latents (upstream issues #924/#927; the ACESTEP_DTYPE hint in the error text is NOT
                    read by the code). "float32" converts DiT / text encoder / VAE after init to avoid that.
  STORAGE_ACCOUNT, CONTAINER, AZURE_CLIENT_ID
"""
import datetime, gc, io, json, os, sys, time, traceback

import numpy as np
import torch
import scipy.io.wavfile as wavfile

PROMPT = os.getenv("PROMPT", "soft, gentle, calm, mellow, acoustic guitar, piano, soft male vocal, ballad, slow tempo")
LYRICS = os.getenv("LYRICS", "").replace("\\n", "\n").strip()
DURATION = float(os.getenv("DURATION_SEC", "60"))
SEED = int(os.getenv("SEED", "42"))
BPM = int(os.environ["BPM"]) if os.getenv("BPM") else None
LM_MODEL = os.getenv("V15_LM_MODEL", "acestep-5Hz-lm-1.7B")
LM_BACKEND = os.getenv("V15_LM_BACKEND", "pt")
QUANT = os.getenv("V15_QUANT") or None
DTYPE = os.getenv("V15_DTYPE", "float32")
VARIANTS = [v.strip() for v in os.getenv("V15_VARIANTS", "turbo_nolm,turbo_lm,sft_nolm").split(",") if v.strip()]
SEEDS = [int(x) for x in os.getenv("V15_SEEDS", "").split(",") if x.strip()] or [SEED]

# turbo: guidance is baked into distillation (ignored), shift=3.0 recommended; sft/base use CFG ~7 and default shift 1.0
# cot=True (default) lets the LM rewrite the caption and infer BPM/key/language even when thinking=False ("nolm" is NOT LM-free!).
# The *_pure variants switch every LM step off, so the DiT receives exactly the caption/lyrics/BPM we pass (clean A/B).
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
    svc.get_blob_client(os.getenv("CONTAINER", "songs"), name).upload_blob(data)


def to_wav16(tensor, sr):
    x = tensor.detach().cpu().float().numpy()          # [channels, samples]
    x = np.clip(x.T, -1.0, 1.0)
    buf = io.BytesIO()
    wavfile.write(buf, sr, (x * 32767.0).astype(np.int16))
    return buf.getvalue()


def to_pcm16(tensor):
    x = tensor.detach().cpu().float().numpy()          # [channels, samples]
    return (np.clip(x.T, -1.0, 1.0) * 32767.0).astype(np.int16)


def pcm_to_wav(pcm, sr):
    buf = io.BytesIO()
    wavfile.write(buf, sr, pcm)
    return buf.getvalue()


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


def main():
    from acestep.handler import AceStepHandler
    from acestep.llm_inference import LLMHandler
    from acestep.inference import GenerationParams, GenerationConfig, generate_music
    from acestep.model_downloader import ensure_main_model, ensure_dit_model, ensure_lm_model, get_checkpoints_dir, get_project_root

    unknown = [v for v in VARIANTS if v not in CONFIGS]
    if unknown:
        raise SystemExit(f"unknown variants: {unknown}; choose from {list(CONFIGS)}")

    root = str(get_project_root())
    ckpt = get_checkpoints_dir()
    log(f"cuda={torch.cuda.is_available()} device={torch.cuda.get_device_name(0) if torch.cuda.is_available() else '-'} "
        f"capability={torch.cuda.get_device_capability(0) if torch.cuda.is_available() else '-'}")
    log(f"caption={PROMPT!r}\nlyrics_chars={len(LYRICS)} duration={DURATION}s seed={SEED} variants={VARIANTS} lm={LM_MODEL}/{LM_BACKEND} quant={QUANT}")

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
    results, current_dit, dit_handler = {}, None, None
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
            try:
                cot = cfg.get("cot", True)
                params = GenerationParams(
                    task_type="text2music", caption=PROMPT, lyrics=LYRICS, instrumental=False, vocal_language="en",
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
                wav = pcm_to_wav(pcm, sr)
                name = f"{date}/v15-{tag}-{datetime.datetime.utcnow():%H%M%S}.wav"
                upload(name, wav)
                log(f"AUDIO[{tag}] seconds={pcm.shape[0]/sr:.1f} sr={sr} channels={pcm.shape[1]}")
                if pcm.shape[0] / sr > 90:     # long songs: also upload 60 s parts (log-based download is capped at ~64 MB)
                    seg = sr * 60
                    for i, k in enumerate(range(0, pcm.shape[0], seg), start=1):
                        part = name.replace(".wav", f"-part{i}.wav")
                        upload(part, pcm_to_wav(pcm[k:k + seg], sr))
                        log(f"uploaded {part} part of {name}")
                meta = {k: v for k, v in (res.extra_outputs or {}).items() if k in ("lm_metadata", "time_costs")}
                log(f"META[{tag}] " + json.dumps(meta, default=str, ensure_ascii=True)[:1500])
                log(f"uploaded {name} {len(wav)} bytes")
                log(f"VARIANT_DONE {tag} {time.time()-t1:.0f}s")
                results[tag] = name
            except Exception as e:  # keep going: one failing variant must not lose the others
                log(f"VARIANT_FAILED {tag}: {e!r}")
                mem_report(f"{tag}@fail")
                traceback.print_exc(); sys.stdout.flush()
                gc.collect(); torch.cuda.empty_cache()
    log("SUMMARY " + json.dumps(results))
    if not results:
        sys.exit(1)


if __name__ == "__main__":
    main()
