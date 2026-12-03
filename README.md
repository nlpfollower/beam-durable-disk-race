# beam-disk-race-demo

A Beam DurableDisk loses its last save when a container on another machine
opens the disk before that save finishes uploading. This repo reproduces it
with four small pods.

## Run it

```bash
pip install beam-client   # the beam CLI and the beam package
cp .env.example .env      # then put your API key in .env, or run `beam login`
./demo.sh
```

It takes a few minutes and runs four pods with 1 CPU and 1 GiB each. Pod A
also gets a GPU, for about a minute. When the script ends, Ctrl+C included, it
stops the pods it started and unregisters its disks. What the disks saved
stays in the workspace's bucket, because Beam has no way to erase it.

Set these in the environment or in `.env`:

| Variable | Default | What it sets |
| --- | --- | --- |
| `BEAM_TOKEN` | | Your Beam API key, if you haven't run `beam login` |
| `DEMO_GPU` | `any` | The GPU pod A asks for: `any`, a type such as `H100` or `T4`, or several such as `T4,A10G`, tried in order |
| `DEMO_FILES` | 5000 | Files pod A writes. A's save uploads about 200 files a second, so more files make the race window longer. |
| `DEMO_ROUNDS` | 3 | Rounds to try. B sees A's files only if it starts after A's save has finished; then the script tries again with a new disk. |
| `BEAM` | `beam` | The beam executable, if `beam` isn't on your PATH |

### Logs

Each run keeps its logs in `logs/<time>/`:

- `demo.log`: what the script printed, with UTC times, plus each pod's
  container ID and when each save finished. Start here.
- `round<N>-S-seed.log`, `round<N>-A-write.log`, `round<N>-B-read.log`,
  `round<N>-C-read.log`: one pod's `beam run` output, with a line before it
  saying what the pod does and one after it saying when `beam run` ended. The
  pod itself prints only its `SAW`/`NO before-a.txt`, `WROTE` and `FOUND`
  lines; the rest is beam preparing and starting it. `beam run` usually ends
  with `✗ Unable to connect to gateway.`: it loses its connection to the pod as
  the pod exits. The pod had already finished.

## What it does

0. Pod S writes one file, `before-a.txt`, to a new disk and exits. Once S's
   save has finished, that file is the disk's version from before A.
1. Pod A, which asks for a GPU, checks that `before-a.txt` is there, writes
   its files and exits. Beam starts uploading the disk, about 25 s for 5,000
   files, and lists A as STOPPING until it's done.
2. Right away, pod B opens the same disk, looks for `before-a.txt` and counts
   A's files.
3. Once A has left `beam container list`, pod C does the same.

B asks for no GPU, and Beam never runs a pod that asks for a GPU on a machine
without one, or the other way round (`pkg/scheduler/scheduler.go:1112` in
beta9). So B always runs on another machine than A. Nothing there knows that
A's save is still running, so B starts at once with the version from before A
and saves that version again when it exits. Its save outranks A's, so C finds
`before-a.txt` and none of A's files: the disk has gone back to before A.
That B and C see `before-a.txt` shows they got a real, older version of the
disk, not an empty or broken one.

The GPU is there only to keep B off A's machine. On A's machine, B waits for
A's upload and sees every file. Without the GPU, Beam picked B's machine, and
B landed on another machine in only 4 of 9 tries on 2 Dec 2026.

## Example: the files lost (2 Dec 2026)

```
Round 1, disk race-demo-20261202-160404
0. Pod S writes one file, before-a.txt, to the new disk and exits. Once its
   save has finished, that's the disk's version from before A.
   S's save has finished, so before-a.txt is the disk's latest version.
1. Pod A writes 5000 small files to the disk and exits. It asks for a GPU,
   so Beam runs it on a GPU machine, where B, which asks for none, can't run.
   A ran on machine 58ddbb49. It found before-a.txt, so it started from S's version.
   Beam is now saving A's disk to cloud storage.
2. Right away, pod B opens the same disk on a machine without a GPU and looks at it.
   B ran on machine 71e7e60c and started 2 s after we asked.
   It found before-a.txt and 0 of A's 5000 files.
3. Once A's save has finished, pod C opens the disk and looks at it.
   C found before-a.txt and 0 of A's 5000 files.

Result
   A's 5000 files are LOST.
   The disk is back at its version from before A: before-a.txt is there, and
   none of A's files are.
   A ran on machine 58ddbb49 and B on machine 71e7e60c. Nothing on B's machine
   knew that A's save was still running, so B got the version from before A.
   When B exited, Beam saved that too. B's save started after A's, so Beam
   treats it as the newest version. A's files are still in cloud storage, but
   the disk no longer shows them.

The disk's saved versions, highest rank first
   760d4ccd  C's save started 00:04:46 UTC       22 bytes   <- the disk opens this one
   268b1759  B's save started 00:04:21 UTC       22 bytes
   eeaf872a  A's save started 00:04:13 UTC   48,912 bytes
   60a76215  S's save started 00:04:06 UTC       22 bytes
```

B's and C's versions are 22 bytes, exactly S's `before-a.txt`. A's version is
that file plus A's 48,890 bytes. A's save took 27 s: A left the container list
at 00:04:40 UTC, 23 s after B had opened the disk.

## Look inside a disk yourself

Beam's dashboard and CLI can't list a disk's files. They show disks and their
saved versions, with sizes (`beam disk snapshots DISK`). To see what's on a
disk, open it in a pod like C, from `pod/`:

```bash
cd pod
DEMO_DISK=race-demo-20261202-160404 beam run app.py:pod   # prints SAW/NO before-a.txt and FOUND n FILES
beam disk delete --yes race-demo-20261202-160404          # unregister it again
```

This works after the script has unregistered the disk too: opening a disk by
name restores its newest saved version and registers the name again. Like
every pod that opens the disk, this one saves it again when it exits, so the
list of versions grows by one.

## Why it happens

Code pointers, in beta9 at commit 3c06dedf:

- `pkg/worker/durable_disk.go:224`, `:331`, `:396-440`: opening and saving a
  disk both take a `flock` on a file in the worker's own disk folder. That's
  the only wait, and it exists on one machine.
- `pkg/worker/durable_disk.go:605`, `pkg/repository/disk_postgres.go:457-466`:
  opening restores the published snapshot with the highest generation. An
  upload in progress has no row yet.
- `pkg/worker/durable_disk.go:465-470`, `:589-597`: a save takes its parent and
  its generation, the worker's clock, when it starts.
- `pkg/repository/disk_postgres.go:253`, reached through
  `pkg/gateway/services/repository/backend_repo.go:198-227`: the row is
  inserted without checking that its parent is still the latest.
- `pkg/abstractions/common/instance.go:427-437`: the rule that makes a new
  container wait for a STOPPING writer exists, but only in an app's
  autoscaler. `beam run` goes straight to `scheduler.Run`
  (`pkg/abstractions/pod/pod.go:577`).
- `pkg/worker/durable_disk.go:325-332`: the exit save runs for read-only
  mounts too, so `read_only=True` doesn't protect a disk.

## Files

- `demo.sh`: runs the rounds and prints the verdict
- `pod/app.py`: the pod, with 1 CPU, 1 GiB, a 10Gi DurableDisk at `/disk`, and
  the GPU in `DEMO_GPU` (pod A only)
- `pod/disk_demo.py`: runs inside the pod: writes `before-a.txt`, writes N
  files, or looks for `before-a.txt` and counts the files
- `beamjson.py`: reads `beam ... --format json` output
- `.env.example`: copy it to `.env` for your API key
