#!/usr/bin/env python3
"""Point a job in launchd's system cache at another program.

    tools/redwood/launchd-cache.py CACHE JOB.plist PROGRAM

iOS 16's launchd does not scan /System/Library/LaunchDaemons at boot: it loads
the pre-built dictionary at /System/Library/xpc/launchd.plist, which maps each
job plist path to its parsed contents (the "system library tree state" cache).
A job plist that is not in that dictionary is never started, no matter what is
on disk -- which is why /System/Library/LaunchDaemons/org.redwood.gltest.plist
never ran. Editing the job plist on disk is not enough either: launchd uses the
cached dictionary. This script rewrites the cache entry, adding it if needed.

Only the LaunchDaemons dictionary is touched; the other keys (AppExtensions,
Symlinks, SystemLibraryTreeState, VersionNumber) are preserved as loaded.
"""

import os
import plistlib
import sys
import tempfile


def job_dict(label, program):
    return {
        "Label": label,
        "ProgramArguments": [program],
        "RunAtLoad": True,
        "ProcessType": "Interactive",
        "EnablePressuredExit": False,
        "EnableTransactions": False,
        "StandardOutPath": "/dev/console",
        "StandardErrorPath": "/dev/console",
    }


def main(argv):
    if len(argv) != 4:
        sys.stderr.write("usage: launchd-cache.py CACHE JOB.plist PROGRAM\n")
        return 2
    cache_path, job_path, program = argv[1:]

    with open(cache_path, "rb") as f:
        cache = plistlib.load(f)
    jobs = cache["LaunchDaemons"]

    old = jobs.get(job_path)
    if isinstance(old, dict) and "Label" in old:
        label = old["Label"]
        action = "updated"
    else:
        label = os.path.basename(job_path)
        if label.endswith(".plist"):
            label = label[: -len(".plist")]
        action = "added"

    jobs[job_path] = job_dict(label, program)

    d = os.path.dirname(cache_path) or "."
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".launchd.plist.")
    try:
        with os.fdopen(fd, "wb") as f:
            plistlib.dump(cache, f, fmt=plistlib.FMT_BINARY, sort_keys=False)
            f.flush()
            os.fsync(f.fileno())
        try:
            os.chmod(tmp, 0o644)
            os.chown(tmp, 0, 0)
        except OSError:
            # HFS+ mounted with noowner: the mount's uid/gid already apply.
            pass
        os.replace(tmp, cache_path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise

    with open(cache_path, "rb") as f:
        check = plistlib.load(f)["LaunchDaemons"].get(job_path)
    if check != job_dict(label, program):
        sys.stderr.write("launchd-cache.py: verification failed for %s\n" % job_path)
        return 1

    print("%s %s in %s -> %s" % (action, label, cache_path, program))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
