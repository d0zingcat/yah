"""Generate the manifest from a YaH commit publicly reachable on GitHub."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
source = "Shared/RimeData"


def git(*args):
    return subprocess.check_output(["git", *args], cwd=root)


revision = git("rev-parse", sys.argv[1]).decode().strip()
files = []
for path in git("ls-tree", "-r", "--name-only", revision, source).decode().splitlines():
    relative = path.removeprefix(source + "/")
    if not (relative.startswith("cn_dicts/") or relative == "radical_pinyin.dict.yaml"
            or (relative.startswith("build/") and relative.endswith(".bin"))):
        continue
    data = git("show", f"{revision}:{path}")
    if (root / path).read_bytes() != data:
        sys.exit(f"{path} differs from {revision}")
    files.append({"path": relative, "size": len(data), "sha256": hashlib.sha256(data).hexdigest()})

if not any(file["path"] == "build/rime_ice.table.bin" for file in files):
    sys.exit("The selected revision has no deployed rime-ice table")
(root / source / "download.json").write_text(json.dumps({"revision": revision, "files": files}, indent=2) + "\n")
