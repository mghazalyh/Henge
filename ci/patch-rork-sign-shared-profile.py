#!/usr/bin/env python3
"""Apply an exact, reviewable Foundry patch to pinned RorkSign 0.6.5."""
import hashlib
import json
import pathlib
import shutil
import subprocess
import sys

root = pathlib.Path(__file__).resolve().parent
checkout = pathlib.Path(sys.argv[1]).resolve()
expected = "ce7fc756aeb525bc507c2e91438730991b7f4531"
actual = subprocess.check_output(["git", "-C", str(checkout), "rev-parse", "HEAD"], text=True).strip()
if actual != expected:
    raise SystemExit(f"Unexpected RorkSign revision: {actual}")
spec = json.loads((root / "rork-sign-shared-profile.json").read_text())
for entry in spec:
    target = checkout / entry["path"]
    data = target.read_bytes()
    # Git object ID uses a literal NUL byte separator.
    blob = hashlib.sha1(b"blob " + str(len(data)).encode() + bytes([0]) + data).hexdigest()
    if blob != entry["sha"]:
        raise SystemExit(f"Unexpected original blob {target}: {blob}")
    source = data.decode("utf-8")
    for old, new in entry["patches"]:
        if source.count(old) != 1:
            raise SystemExit(f"Patch context not unique: {target}: {old[:80]}")
        source = source.replace(old, new, 1)
    target.write_text(source)
    print("Patched", entry["path"])
for source, dest in [
    ("FoundrySharedProfilePolicy.swift", "Sources/RorkSign/Bundle/FoundrySharedProfilePolicy.swift"),
    ("FoundrySharedProfilePolicyTests.swift", "Tests/RorkSignTests/FoundrySharedProfilePolicyTests.swift"),
]:
    target = checkout / dest
    if target.exists():
        raise SystemExit(f"Unexpected existing file: {target}")
    shutil.copyfile(root / source, target)
    print("Added", dest)
