#!/usr/bin/env bash
# Usage: ./demo.sh
#
# Shows a Beam DurableDisk losing data, with four small pods on one new disk:
#   S  writes one file, before-a.txt, and exits. Once its save has finished,
#      that's the disk's version from before A.
#   A  writes 5,000 small files to the disk and exits. Beam then saves the
#      disk to cloud storage in the background, which takes about 30 seconds.
#   B  opens the disk right away, while A's save is still running.
#   C  opens the disk after A's save has finished.
# A asks for a GPU and B doesn't, and Beam never runs a pod that asks for a GPU
# on a machine without one, or the other way round. So B always runs on another
# machine than A, where nothing makes it wait: it gets the version from before
# A, saves it again when it exits, and Beam ranks B's save above A's because it
# started later. C then finds before-a.txt and none of A's files. (On A's
# machine, B would wait for A's save and see every file.) If B still sees A's
# files, because it started after A's save had finished, the script tries again
# with a new disk, up to DEMO_ROUNDS rounds (3).
#
# Needs the beam CLI, signed in: `beam login`, or BEAM_TOKEN set in the
# environment or in .env (see .env.example). Set BEAM to use another beam
# executable. DEMO_FILES (5000) sets how many files A writes, and DEMO_GPU
# (any) the GPU A asks for.
# Each run's logs go to logs/<time>/: demo.log has what this script printed,
# with UTC times, and round<N>-<pod>.log has one pod's `beam run` output.
# On exit, Ctrl+C included, the script stops the pods it started and then
# unregisters its disks. That only takes them off `beam disk list`: the
# versions they saved stay stored in the workspace, because Beam has no
# command that deletes them.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# Settings such as BEAM_TOKEN and BEAM can go in .env; see .env.example.
if [ -f "$HERE/.env" ]; then
    set -a
    . "$HERE/.env"
    set +a
fi
BEAM="${BEAM:-beam}"
if ! command -v "$BEAM" >/dev/null; then
    echo "Can't find the beam CLI ($BEAM). Install it with \`pip install beam-client\`," >&2
    echo "or set BEAM to its path in .env (see .env.example)." >&2
    exit 1
fi
ROUNDS="${DEMO_ROUNDS:-3}"
GPU="${DEMO_GPU:-any}"
export DEMO_FILES="${DEMO_FILES:-5000}"
LOGS="$HERE/logs/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOGS"
{
    echo "demo.sh, started $(date '+%Y-%m-%d %H:%M:%S %Z') with $("$BEAM" --version 2>&1 | head -n 1)."
    echo "Pod A writes $DEMO_FILES files on a GPU machine (DEMO_GPU=$GPU); up to $ROUNDS rounds."
    echo "Times below are UTC, like Beam's snapshot times. Each pod's own output is in the"
    echo "round<N>-<pod>.log files next to this one."
} >"$LOGS/demo.log"

# say TEXT: prints TEXT and adds it to demo.log with the time. note TEXT: only adds it.
say() { echo "$*"; note "$*"; }
note() { printf '%s\n' "$*" | sed "s/^/$(date -u +%H:%M:%S)  /" >>"$LOGS/demo.log"; }
step() { printf '\n\033[1m%s\033[0m\n' "$*"; echo >>"$LOGS/demo.log"; note "$*"; }
# fail TEXT: says TEXT on stderr and stops.
fail() { say "$*" >&2; exit 1; }
json() { python3 "$HERE/beamjson.py" "$@"; }

# worker ID: the machine a container runs on; nothing once it's gone.
worker() { "$BEAM" container list --format json 2>/dev/null | json worker "$1" || true; }

# listed ID...: those of these containers that Beam still lists.
listed() {
    [ $# -gt 0 ] || return 0
    "$BEAM" container list --format json 2>/dev/null | json listed "$@" || true
}

# kill_tree PID: stops a process and everything it started.
kill_tree() {
    local child
    for child in $(pgrep -P "$1"); do kill_tree "$child"; done
    kill "$1" 2>/dev/null
}

# Runs on every exit and unregisters the disks. If the run stopped early, on
# Ctrl+C or an error, it first kills the `beam run` processes (they run in the
# background, which makes them ignore Ctrl+C), stops this run's containers and
# waits for them to go, since a pod that starts later would register its disk
# again. A run that ends as it should clears STOP_PODS: its pods have all run.
DISKS=()
STOP_PODS=1
cleanup() {
    set +e
    trap 'skip=1' INT
    trap '' TERM HUP
    local pid live='' skip='' waited=0 tell=note
    if [ -n "$STOP_PODS" ]; then
        tell=say
        for pid in $(jobs -p); do kill_tree "$pid"; done
        live="$(listed $(grep -ohE 'pod-[0-9a-f-]+' "$LOGS"/*.log 2>/dev/null | sort -u))"
    fi
    if [ -n "$live" ]; then
        say "Stopping the containers this run started: $live"
        say "Waiting for them to go, then unregistering the disks (Ctrl+C to skip the wait)."
        "$BEAM" container stop $live >/dev/null 2>&1
        while [ -z "$skip" ] && [ "$waited" -lt 180 ] && [ -n "$(listed $live)" ]; do
            sleep 3
            waited=$((waited + 3))
        done
    fi
    for disk in ${DISKS[@]+"${DISKS[@]}"}; do
        $tell "$("$BEAM" disk delete --yes "$disk" 2>&1)"
    done
}
trap cleanup EXIT
trap 'echo; say "Interrupted."; exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# found NAME: the number in pod NAME's "FOUND n FILES" line.
found() { grep -o "FOUND [0-9]* FILES" "$LOGS/$1.log" | grep -o "[0-9][0-9]*" | tail -n 1 || true; }
# saw_seed NAME: SAW or NO, from pod NAME's "SAW before-a.txt" or "NO before-a.txt" line.
saw_seed() { grep -oE "(SAW|NO) before-a.txt" "$LOGS/$1.log" | tail -n 1 | cut -d' ' -f1 || true; }
# seen NAME: what reader pod NAME found on the disk, in words.
seen() {
    local seed="before-a.txt" files
    files="$(found "$1")"
    case "$(saw_seed "$1")" in
        NO) seed="no before-a.txt" ;;
        SAW) ;;
        *) seed="before-a.txt: ?" ;;
    esac
    echo "$seed and ${files:-?} of A's $DEMO_FILES files"
}

# start_pod NAME MODE GPU ABOUT: runs the pod in the background, asking for GPU
# (none if empty). logs/<time>/NAME.log gets ABOUT (what the pod does), the
# output of `beam run`, then how it ended.
# ABOUT mustn't contain "pod-" or the pod's own WROTE, FOUND, SAW or NO lines:
# the script finds those in the log.
start_pod() {
    local log="$LOGS/$1.log" status=0
    {
        echo "$4"
        echo "Disk $DEMO_DISK. Below is the output of \`beam run app.py:pod\` with DEMO_MODE=$2${3:+ and DEMO_GPU=$3}, started at $(date -u +%H:%M:%S) UTC."
        echo
        (cd "$HERE/pod" && DEMO_MODE="$2" DEMO_GPU="$3" "$BEAM" run app.py:pod) || status=$?
        echo
        echo "beam run ended at $(date -u +%H:%M:%S) UTC with exit status $status."
        if grep -q "Unable to connect to gateway" "$log"; then
            echo "\"Unable to connect to gateway\" means beam run lost its connection to the pod as the pod exited. The pod had already finished."
        fi
    } >"$log" 2>&1 &
    POD_PID=$!
}

# wait_for NAME TEXT: waits until pod NAME prints TEXT, then sets POD_ID to its container.
wait_for() {
    local waited=0
    until grep -qs "$2" "$LOGS/$1.log"; do
        if ! kill -0 "$POD_PID" 2>/dev/null || [ "$waited" -ge 1200 ]; then
            grep -qs "$2" "$LOGS/$1.log" && break
            cat "$LOGS/$1.log" >&2
            fail "Pod $1 never printed \"$2\". Its output is in $1.log."
        fi
        if [ "$waited" = 60 ]; then
            say "   Still waiting for it to start. Its output so far is in $1.log."
        fi
        sleep 1
        waited=$((waited + 1))
    done
    POD_ID="$(grep -oE 'pod-[0-9a-f-]+' "$LOGS/$1.log" | head -n 1 || true)"
    note "   Container ${POD_ID:-?}. Its output is in $1.log."
}

# wait_gone ID: waits until the container has left the container list.
wait_gone() {
    local start=$SECONDS
    while [ -n "$(worker "$1")" ]; do
        if [ $((SECONDS - start)) -ge 1800 ]; then
            fail "Container $1 is still listed after 30 minutes; giving up."
        fi
        sleep 5
    done
    note "   Container $1 has left the container list: its save has finished."
}

for round in $(seq 1 "$ROUNDS"); do
    export DEMO_DISK="race-demo-$(date +%Y%m%d-%H%M%S)"
    DISKS+=("$DEMO_DISK")
    s="round$round-S-seed" a="round$round-A-write" b="round$round-B-read" c="round$round-C-read"
    step "Round $round, disk $DEMO_DISK"

    say "0. Pod S writes one file, before-a.txt, to the new disk and exits. Once its"
    say "   save has finished, that's the disk's version from before A."
    start_pod "$s" seed "" "Round $round, pod S: writes one file, before-a.txt, to the new disk, then exits."
    s_pid=$POD_PID
    wait_for "$s" "WROTE"
    wait_gone "$POD_ID"
    wait "$s_pid" || true
    say "   S's save has finished, so before-a.txt is the disk's latest version."

    say "1. Pod A writes $DEMO_FILES small files to the disk and exits. It asks for a GPU,"
    say "   so Beam runs it on a GPU machine, where B, which asks for none, can't run."
    start_pod "$a" write "$GPU" "Round $round, pod A: writes $DEMO_FILES small files to the disk on a GPU machine, then exits."
    a_pid=$POD_PID
    wait_for "$a" "WROTE"
    a_id=$POD_ID
    a_worker="$(worker "$a_id")"
    if [ "$(saw_seed "$a")" = SAW ]; then
        say "   A ran on machine ${a_worker:-?}. It found before-a.txt, so it started from S's version."
    else
        say "   A ran on machine ${a_worker:-?}. Unexpected: it didn't find before-a.txt."
    fi
    say "   Beam is now saving A's disk to cloud storage."

    say "2. Right away, pod B opens the same disk on a machine without a GPU and looks at it."
    b_start=$SECONDS
    start_pod "$b" read "" "Round $round, pod B: opens the disk on a machine without a GPU right after A exits, while A's save is still running, and looks at it."
    b_pid=$POD_PID
    wait_for "$b" "FOUND"
    b_wait=$((SECONDS - b_start))
    b_worker="$(worker "$POD_ID")"
    b_files="$(found "$b")"
    say "   B ran on machine ${b_worker:-?} and started ${b_wait} s after we asked."
    say "   It found $(seen "$b")."
    wait "$b_pid" || true

    if [ "$b_files" = "$DEMO_FILES" ]; then
        if [ -n "$b_worker" ] && [ "$b_worker" = "$a_worker" ]; then
            say "   B landed on A's machine, so it waited for A's save and saw every file."
        else
            say "   B started after A's save had finished, so it saw every file. A higher"
            say "   DEMO_FILES makes A's save take longer."
        fi
        say "   Starting over with a new disk."
        wait_gone "$a_id"
        wait "$a_pid" || true
        continue
    fi

    say "3. Once A's save has finished, pod C opens the disk and looks at it."
    wait_gone "$a_id"
    wait "$a_pid" || true
    start_pod "$c" read "" "Round $round, pod C: opens the disk after A's save has finished, and looks at it."
    wait_for "$c" "FOUND"
    c_files="$(found "$c")"
    wait "$POD_PID" || true
    say "   C found $(seen "$c")."

    step "Result"
    if [ "$b_files" = 0 ] && [ "$c_files" = 0 ]; then
        b_got="an empty disk"
        say "   A's $DEMO_FILES files are LOST."
        if [ "$(saw_seed "$b")" = SAW ] && [ "$(saw_seed "$c")" = SAW ]; then
            b_got="the version from before A"
            say "   The disk is back at its version from before A: before-a.txt is there, and"
            say "   none of A's files are."
        fi
        say "   A ran on machine $a_worker and B on machine $b_worker. Nothing on B's machine"
        say "   knew that A's save was still running, so B got $b_got."
        say "   When B exited, Beam saved that too. B's save started after A's, so Beam"
        say "   treats it as the newest version. A's files are still in cloud storage, but"
        say "   the disk no longer shows them."
    else
        say "   Unexpected: B found ${b_files:-?} of A's files and C found ${c_files:-?}. Logs: $LOGS"
    fi
    step "The disk's saved versions, highest rank first"
    say "$("$BEAM" disk snapshots "$DEMO_DISK" --format json 2>/dev/null | json snapshots S A B C || true)"
    echo
    say "Unregistering the demo disks. Beam keeps the versions they saved, since it has"
    say "no command that deletes them. Logs: $LOGS/demo.log"
    STOP_PODS=
    exit 0
done

STOP_PODS=
step "Result"
say "   B saw every file in all $ROUNDS rounds, so nothing was lost this time."
say "   Unregistering the demo disks. Beam keeps the versions they saved, since it has"
say "   no command that deletes them. Logs: $LOGS/demo.log"
