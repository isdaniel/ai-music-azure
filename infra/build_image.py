#!/usr/bin/env python3
"""Build one image in Azure Container Registry (cloud build, no local docker). Used by Terraform (terraform_data + local-exec).

  python build_image.py --registry <acr name> --image <repo:tag> --dockerfile <file> --context <dir> [--attempts 3]

* Skips the build when <repo:tag> already exists in the registry (tags are content hashes, so "exists" means "up to date").
* Retries failed builds: transient registry errors (Docker Hub token timeouts: "context deadline exceeded") are common.
Standard library only; needs the Azure CLI logged in.
"""
import argparse, os, re, shutil, subprocess, sys, time


def az(*args, check=True, cwd=None):
    exe = shutil.which("az")
    if not exe:
        sys.exit("ERROR: Azure CLI ('az') not found in PATH")
    env = dict(os.environ, PYTHONUTF8="1", PYTHONIOENCODING="utf-8", AZURE_CORE_ONLY_SHOW_ERRORS="true")
    p = subprocess.run([exe, *map(str, args)], capture_output=True, env=env, cwd=cwd)
    out, err = p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")
    if check and p.returncode != 0:
        raise RuntimeError(f"az {' '.join(map(str, args[:3]))} failed: {err.strip()[:500]}")
    return p.returncode, out.strip(), err


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--registry", required=True)
    ap.add_argument("--image", required=True, help="repository:tag")
    ap.add_argument("--dockerfile", required=True, help="file name inside --context")
    ap.add_argument("--context", required=True)
    ap.add_argument("--attempts", type=int, default=3)
    a = ap.parse_args()

    rc, _, _ = az("acr", "repository", "show", "-n", a.registry, "--image", a.image, "-o", "none", check=False)
    if rc == 0:
        print(f"image {a.image} already exists in {a.registry} - skipping the build")
        return

    for attempt in range(1, a.attempts + 1):
        print(f"[{a.image}] queue build (attempt {attempt}/{a.attempts})", flush=True)
        # -f is resolved relative to the current directory, so run from the context directory
        _, _, err = az("acr", "build", "-r", a.registry, "-t", a.image, "-f", a.dockerfile, "--no-logs", "--no-wait", ".",
                       "-o", "none", cwd=a.context)
        m = re.search(r"build with ID:\s*(\w+)", err)
        if m:
            run = m.group(1)
        else:                                           # fall back to "the newest run"
            time.sleep(5)
            _, run, _ = az("acr", "task", "list-runs", "-r", a.registry, "--top", "1", "--query", "[0].runId", "-o", "tsv")
        status, t0 = "", time.time()
        while time.time() - t0 < 3600:
            _, status, _ = az("acr", "task", "show-run", "-r", a.registry, "--run-id", run, "--query", "status", "-o", "tsv", check=False)
            print(f"[{a.image}] run {run}: {status}", flush=True)
            if status in ("Succeeded", "Failed", "Canceled", "Error", "Timeout"):
                break
            time.sleep(20)
        if status == "Succeeded":
            return
        print(f"[{a.image}] build {run} ended with '{status}'. Logs: az acr task logs -r {a.registry} --run-id {run}", flush=True)
        time.sleep(10)
    sys.exit(f"ERROR: build of {a.image} failed after {a.attempts} attempts")


if __name__ == "__main__":
    main()
