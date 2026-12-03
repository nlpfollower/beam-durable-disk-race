"""The pod that ../demo.sh runs, always on the disk named by DEMO_DISK.

    DEMO_MODE=seed    writes one file, /disk/before-a.txt, then exits
    DEMO_MODE=write   writes DEMO_FILES small files to /disk, then exits
    DEMO_MODE=read    looks for before-a.txt and counts the other files, then exits
    DEMO_GPU          the GPU to ask for: "any", a type such as "H100", or
                      several such as "T4,A10G", tried in order; unset for none

Each `beam run` of it is a separate pod run, as when someone re-runs a script.
"""

import os

from beam import DurableDisk, Image, Pod

MODE = os.environ.get("DEMO_MODE", "read")
DISK = os.environ["DEMO_DISK"]
FILES = os.environ.get("DEMO_FILES", "5000")
# Beam never runs a pod that asks for a GPU on a machine without one, or the
# other way round, so a GPU keeps this pod off the machines of the others.
GPUS = [gpu.strip() for gpu in os.environ.get("DEMO_GPU", "").split(",") if gpu.strip()]

pod = Pod(
    name=f"race-demo-{MODE}",
    cpu=1,
    memory="1Gi",
    gpu=GPUS or "",
    image=Image(python_version="python3.12"),
    # Read-write, like the reopen in the bug. Read-only wouldn't change the
    # outcome: a read-only container also publishes a snapshot when it exits.
    disks=[DurableDisk(name=DISK, size="10Gi", mount_path="/disk")],
    entrypoint=["python3.12", "-u", "disk_demo.py", MODE, FILES],
)
