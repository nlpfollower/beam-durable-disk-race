"""Reads `beam ... --format json` output on stdin for demo.sh.

    beamjson.py worker CONTAINER_ID   the worker (machine) the container is on;
                                      prints nothing once it's gone
    beamjson.py listed CONTAINER_ID...  those of the containers still listed
    beamjson.py snapshots [POD...]    a disk's snapshots, highest rank first; with
                                      one POD per snapshot, oldest first, each
                                      is named after the pod whose save it is
"""

import datetime
import json
import sys


def payload():
    # Skip anything printed before the JSON itself.
    lines = sys.stdin.read().splitlines()
    for i, line in enumerate(lines):
        if line.startswith(("[", "{")):
            return json.loads("\n".join(lines[i:]))
    return None


if sys.argv[1] == "worker":
    rows = payload() or []
    print(next((r.get("worker_id") or "?" for r in rows if r.get("container_id") == sys.argv[2]), ""))
elif sys.argv[1] == "listed":
    listed = {r.get("container_id") for r in payload() or []}
    print(" ".join(c for c in sys.argv[2:] if c in listed))
else:
    data = payload() or {}
    # A container opens the snapshot with the highest generation: the time its save started.
    snapshots = sorted(data.get("snapshots", []), key=lambda s: s["generation"])
    # Each pod saves the disk when it exits, so with one pod per snapshot the
    # oldest save is the first pod's.
    pods = sys.argv[2:] if len(sys.argv) - 2 == len(snapshots) else [""] * len(snapshots)
    for n, (s, pod) in enumerate(reversed(list(zip(snapshots, pods)))):
        started = datetime.datetime.fromtimestamp(s["generation"] / 1e9, datetime.timezone.utc)
        who = f"{pod}'s save" if pod else "save"
        mark = "   <- the disk opens this one" if n == 0 else ""
        print(f"   {s['id'][:8]}  {who} started {started:%H:%M:%S} UTC  {s['logical_size_bytes']:>7,} bytes{mark}")
