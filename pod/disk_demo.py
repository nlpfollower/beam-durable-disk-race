"""Runs inside the pod.

    disk_demo.py seed      put one file, /disk/before-a.txt, on the disk
    disk_demo.py write N   say whether before-a.txt is there, then put N small
                           files in /disk/files
    disk_demo.py read      say whether before-a.txt is there, and count the
                           files in /disk/files
"""

import os
import sys
import time

SEED = "/disk/before-a.txt"
FOLDER = "/disk/files"


def look_for_seed():
    print(("SAW" if os.path.exists(SEED) else "NO") + " before-a.txt")


if sys.argv[1] == "seed":
    with open(SEED, "w") as f:
        f.write("Written before pod A.\n")
    print("WROTE before-a.txt")
elif sys.argv[1] == "write":
    look_for_seed()
    files = int(sys.argv[2])
    os.makedirs(FOLDER, exist_ok=True)
    for i in range(files):
        with open(f"{FOLDER}/{i:05d}.txt", "w") as f:
            f.write(f"file {i}\n")
    print(f"WROTE {files} FILES")
else:
    look_for_seed()
    found = len(os.listdir(FOLDER)) if os.path.isdir(FOLDER) else 0
    print(f"FOUND {found} FILES")
    # Stay up a few seconds so demo.sh can see which machine this pod is on.
    time.sleep(5)
