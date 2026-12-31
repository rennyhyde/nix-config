"""Import what icloudpd downloaded into Mom's Immich account, without duplicates.

Usage: import.py <root> [--dry-run]     (run through `mom-icloud import`)

A downloaded file is uploaded only if all of these hold:
  - it was never seen in Immich before (state/ledger.json), so a photo Mom deleted in
    Immich does not come back, even after her trash is emptied;
  - its exact bytes are not on the server now (trash included);
  - the server has no file with the same name taken within a day of it. Such files are
    listed in state/held.tsv for review: immich-go may otherwise replace the server copy
    (losing its albums and stack) or add a near-duplicate.
Files that pass are hardlinked into staging/ with their XMP sidecars and uploaded.
"""
import base64
import collections
import datetime as dt
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.request

URL = "http://127.0.0.1:2283"
MEDIA = {".jpg", ".jpeg", ".heic", ".heif", ".png", ".gif", ".tif", ".tiff", ".webp", ".dng",
         ".cr2", ".cr3", ".nef", ".arw", ".raf", ".orf", ".rw2", ".mov", ".mp4", ".m4v", ".avi",
         ".3gp"}
VARIANT = re.compile(r"(-adjusted|_edited(-\d+)?| \(\d+\)|-\d+)$", re.IGNORECASE)
DATE = re.compile(r'DateCreated(?:="|>)([^"<]+)')


def stem(name):
    s = os.path.splitext(name)[0].lower()
    while (m := VARIANT.search(s)) and m.start():
        s = s[: m.start()]
    return s


def server_assets(key):
    page = 1
    while page:
        body = json.dumps({"page": page, "size": 1000, "withDeleted": True, "withStacked": True})
        req = urllib.request.Request(URL + "/api/search/metadata", body.encode(),
                                     {"x-api-key": key, "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=600) as r:
            res = json.load(r)["assets"]
        yield from res["items"]
        page = int(res["nextPage"]) if res.get("nextPage") else None


def load(path, default):
    if os.path.exists(path):
        with open(path) as f:
            return json.load(f)
    return default


def save(path, value):
    with open(path + ".tmp", "w") as f:
        json.dump(value, f)
    os.replace(path + ".tmp", path)


def taken(path):
    """Capture time: from the sidecar, else the file time icloudpd set."""
    if os.path.exists(path + ".xmp"):
        with open(path + ".xmp", errors="replace") as f:
            if m := DATE.search(f.read()):
                try:
                    d = dt.datetime.fromisoformat(m.group(1).replace("Z", "+00:00"))
                    return d.timestamp()
                except ValueError:
                    pass
    return os.path.getmtime(path)


def main():
    root, dry = sys.argv[1], "--dry-run" in sys.argv[2:]
    data, stage, state = (os.path.join(root, n) for n in ("data", "staging", "state"))
    key = os.environ["MOM_API_KEY"]
    ledger_path = os.path.join(state, "ledger.json")
    ledger = set(load(ledger_path, []))
    cache_path = os.path.join(state, "hashes.json")
    cache = load(cache_path, {})

    have, names = set(), collections.defaultdict(list)
    for a in server_assets(key):
        have.add(a["checksum"])
        t = dt.datetime.fromisoformat(a["fileCreatedAt"].replace("Z", "+00:00")).timestamp()
        names[stem(a["originalFileName"])].append(t)
    print(f"Immich: {len(have)} files in Mom's account", flush=True)

    # Group a photo with its edit and Live Photo video, so they are held or sent together.
    groups = collections.defaultdict(list)
    count = collections.Counter()
    seen = set()
    for d, _, files in os.walk(data):
        for name in sorted(files):
            if os.path.splitext(name)[1].lower() not in MEDIA:
                continue
            path = os.path.join(d, name)
            st = os.stat(path)
            ck = f"{path}|{st.st_size}|{int(st.st_mtime)}"
            if ck not in cache:
                h = hashlib.sha1()
                with open(path, "rb") as f:
                    for block in iter(lambda: f.read(4 << 20), b""):
                        h.update(block)
                cache[ck] = base64.b64encode(h.digest()).decode()
                if len(cache) % 500 == 0:
                    save(cache_path, cache)
                    print(f"  hashed {len(cache)} files", flush=True)
            h = cache[ck]
            if h in have:
                count["already in Immich"] += 1
                ledger.add(h)
            elif h in ledger:
                count["sent before, since deleted: left out"] += 1
            elif h not in seen:
                seen.add(h)
                groups[(d, stem(name))].append((path, h))
    save(cache_path, cache)
    save(ledger_path, sorted(ledger))

    send, held = [], []
    for (_, s), members in groups.items():
        clash = any(abs(taken(p) - t) < 86400 for p, _ in members for t in names.get(s, []))
        (held if clash else send).extend(members)
    with open(os.path.join(state, "held.tsv"), "w") as f:
        f.writelines(f"{os.path.relpath(p, data)}\t{h}\n" for p, h in held)
    for k, v in count.items():
        print(f"  {k}: {v}")
    print(f"  held for review (same name and date as a server file): {len(held)}")
    print(f"  to upload: {len(send)} ({sum(os.path.getsize(p) for p, _ in send) / 1e9:.1f} GB)")
    if dry or not send:
        return

    shutil.rmtree(stage, ignore_errors=True)
    for path, _ in send:
        target = os.path.join(stage, os.path.relpath(path, data))
        os.makedirs(os.path.dirname(target), exist_ok=True)
        os.link(path, target)
        if os.path.exists(path + ".xmp"):
            os.link(path + ".xmp", target + ".xmp")

    env = dict(os.environ, IMMICH_GO_UPLOAD_API_KEY=key)  # keeps keys out of `ps`
    admin = os.environ.get("ADMIN_API_KEY")
    if admin:
        env["IMMICH_GO_UPLOAD_ADMIN_API_KEY"] = admin
    log = os.path.join(state, f"upload-{dt.datetime.now():%Y%m%d-%H%M%S}.log")
    rc = subprocess.run(
        [os.environ["IMMICH_GO"], "upload", "from-folder", "--server", URL, "--no-ui",
         "--session-tag", "--on-errors", "continue", "--concurrent-tasks", "2",
         "--client-timeout", "90m", "--log-file", log,
         f"--pause-immich-jobs={'true' if admin else 'false'}", stage], env=env).returncode

    sent = {h for _, h in send}
    arrived = sent & {a["checksum"] for a in server_assets(key)}
    save(ledger_path, sorted(ledger | arrived))
    print(f"\n{len(arrived)} of {len(sent)} files are now in Immich. Log: {log}")
    if rc or len(arrived) < len(sent):
        print("Some did not arrive; run `mom-icloud import` again to retry them.")


main()
