# Beam DurableDisk Snapshot Race Condition

A Beam DurableDisk can lose a pod's changes without any warning. When a pod
exits, Beam uploads a snapshot of the disk in the background. If a container
on another machine opens the disk before that upload finishes, it gets the
disk as it was before the pod ran. When that container exits, even if it only
read the disk, its snapshot overwrites the pod's as the disk's latest version,
and the pod's changes are gone. This repo reproduces it with four small pods:
all 5,000 files pod A writes are discarded.

## Run it

```bash
pip install beam-client   # the beam CLI and the beam package
cp .env.example .env      # then put your API key in .env, or run `beam login`
./demo.sh
```

It takes a few minutes and runs four pods with 1 CPU and 1 GiB each. Pod A
also gets a GPU, for about a minute. When the script ends, it stops the pods
it started and unregisters its disks. Unregistering only takes a disk off
`beam disk list`: the versions it saved stay stored in your workspace, because
Beam has no command that deletes them.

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

0. Pod S writes one file, `before-a.txt`, to a new durable disk and exits.
   Once S's save has finished, that file is the disk's version from before A.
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

The GPU is there only to keep B off A's machine, because on A's machine B
waits for A's upload and sees every file. The bug itself doesn't need a GPU:
Beam can put B on another machine anyway, and then A's files are lost the
same way. We've seen that happen in runs without one.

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

## How to fix

The goal: one writer per disk across all machines, and a save made from an old
version never becomes the latest.

1. **Lock writers across machines.** Take a per-disk lock in Redis when a
   container opens the disk for writing, and release it once its exit save is
   published. beta9 already has a Redis lock (`pkg/common/redis.go:357`);
   today the only disk lock is a file on one machine
   (`pkg/worker/durable_disk.go:396`). B would then wait for A's save and see
   A's files.
2. **Don't save from readers.** Skip the exit save for read-only mounts, as
   the qcow driver already does (`pkg/worker/durable_disk_qcow.go:706`).
3. (Bulletproofing) **Reject stale saves in the database.** In case the lock
   fails, such as when it expires during a long save, this still catches stale
   saves. Record each save as a `pending` row when it starts, with the version
   its container opened, and reject it if another save has started since that
   version. Today a save gets a row only when its upload finishes
   (`pkg/repository/disk_postgres.go:253`), and the version it records is just
   whatever was newest, so nothing can tell it's stale.
