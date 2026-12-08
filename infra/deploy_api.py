"""Package the web API (api/) and deploy it to the Function App. Called by Terraform (terraform_data.deploy_api), usable by hand too.

  python infra/deploy_api.py --resource-group rg-aimusic --app func-aimusic-xxxxxx --source api

Dependencies are installed here as Linux wheels (the Function runs Python 3.11 on Linux), so the package needs no remote build.
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import time
import zipfile

SOURCES = ["function_app.py", "brief.py", "host.json", "requirements.txt"]


def run(cmd, check=True):
    print("+", " ".join(cmd), flush=True)
    r = subprocess.run(cmd, shell=(os.name == "nt" and cmd[0] == "az"), capture_output=True, text=True, encoding="utf-8", errors="replace")
    if r.stdout.strip():
        print(r.stdout.strip()[-1500:])
    if r.returncode != 0:
        print(r.stderr.strip()[-2500:], file=sys.stderr)
        if check:
            sys.exit(r.returncode)
    return r


def build(source, out_zip):
    with tempfile.TemporaryDirectory() as tmp:
        pkgs = os.path.join(tmp, ".python_packages", "lib", "site-packages")
        run([sys.executable, "-m", "pip", "install", "-q", "--target", pkgs, "--platform", "manylinux2014_x86_64",
             "--only-binary=:all:", "--python-version", "3.11", "--implementation", "cp", "-r", os.path.join(source, "requirements.txt")])
        for f in SOURCES:
            shutil.copy(os.path.join(source, f), os.path.join(tmp, f))
        with zipfile.ZipFile(out_zip, "w", zipfile.ZIP_DEFLATED) as z:
            for base, dirs, files in os.walk(tmp):
                dirs[:] = [d for d in dirs if d != "__pycache__"]
                for name in files:
                    full = os.path.join(base, name)
                    z.write(full, os.path.relpath(full, tmp).replace(os.sep, "/"))
    print(f"package: {out_zip} ({os.path.getsize(out_zip) / 1e6:.1f} MB)", flush=True)


def functions_registered(a):
    r = run(["az", "functionapp", "function", "list", "-g", a.resource_group, "-n", a.app, "--query", "[].name", "-o", "tsv"], check=False)
    return r.returncode == 0 and "create_song" in r.stdout and "song_status" in r.stdout and "song_audio" in r.stdout


# The Azure CLI zip deployment may write these two settings, each holding a storage ACCOUNT KEY connection string. This app uses
# identity-based access only (AzureWebJobsStorage__accountName + managed identity), so they are unneeded secrets: remove them.
KEY_SETTINGS = ["AzureWebJobsStorage", "DEPLOYMENT_STORAGE_CONNECTION_STRING"]


def remove_key_settings(a):
    r = run(["az", "functionapp", "config", "appsettings", "list", "-g", a.resource_group, "-n", a.app, "--query", "[].name", "-o", "tsv"], check=False)
    present = [n for n in KEY_SETTINGS if n in r.stdout.split()]
    if present:
        run(["az", "functionapp", "config", "appsettings", "delete", "-g", a.resource_group, "-n", a.app, "--setting-names", *present, "-o", "none"])
        print("removed key-based settings:", ", ".join(present), flush=True)


def set_rolling_update(a):
    """Flex Consumption: drain and replace instances in batches instead of restarting them all (no downtime, running requests finish).
    Not available in the azurerm provider yet, so it is set here (needs az CLI >= 2.87). Failure is only a warning."""
    r = run(["az", "functionapp", "update-strategy", "config", "set", "-g", a.resource_group, "-n", a.app, "--type", "RollingUpdate",
             "-o", "none"], check=False)
    print("update strategy: RollingUpdate" if r.returncode == 0 else f"WARNING: could not set RollingUpdate ({r.stderr.strip()[:200]})", flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--resource-group", required=True)
    ap.add_argument("--app", required=True)
    ap.add_argument("--source", default="../api")
    a = ap.parse_args()
    zip_path = os.path.join(tempfile.gettempdir(), f"{a.app}.zip")
    build(os.path.abspath(a.source), zip_path)
    set_rolling_update(a)
    last = None
    for attempt in range(3):               # right after creation the SCM site may need a minute (role assignments, VNet storage access)
        last = run(["az", "functionapp", "deployment", "source", "config-zip", "-g", a.resource_group, "-n", a.app, "--src", zip_path,
                    "-o", "none"], check=False)
        # On this app the CLI's FINAL health probe fails ("Failed to fetch host key" / "Deployment was successful but the app appears
        # to be unhealthy") although the package is live (the host cannot use AzureWebJobsStorage health checks, see summary report).
        # Accept only that known message; any other error (e.g. HTTP 415/5xx) means the new code is NOT deployed.
        known_probe_failure = ("Deployment endpoint responded" in last.stderr + last.stdout) and (
            "Failed to fetch host key" in last.stderr or "Deployment was successful but the app appears to be unhealthy" in last.stderr)
        if last.returncode == 0 or known_probe_failure:
            remove_key_settings(a)
            print("deployed", flush=True)
            return
        time.sleep(45)
    sys.exit(last.returncode or 1)


if __name__ == "__main__":
    main()
