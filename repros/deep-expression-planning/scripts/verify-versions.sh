#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Plan the same workloads on DataFusion 55.0.0 and 56.0.0 and write one CSV.
# Each configuration is built (release, --locked) into its own target
# directory before any measurement. Every planning run is bounded by
# --timeout-secs; a timeout is recorded as status `timeout`, never as a time.
#
# Usage: scripts/verify-versions.sh [OUTPUT_DIR]
#   OUTPUT_DIR is relative to the caller's working directory and must not
#   exist yet or be empty; default: results/runs/<UTC time>-<commit> in the
#   case directory. The committed evidence in results/ is never written.
#
# OUTPUT_DIR receives:
#   environment.txt    provenance: commit, tree state, toolchain, machine,
#                      start and finish times
#   verification.csv   the measurements, present only once the sweep finished;
#                      until then (or after a failure) they are in
#                      verification.csv.partial

set -euo pipefail

case_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
commit="$(git -C "$case_dir" rev-parse HEAD 2>/dev/null || echo unknown)"
out_dir="${1:-$case_dir/results/runs/$(date -u +%Y%m%dT%H%M%SZ)-${commit:0:7}}"
if [[ -e "$out_dir" && -n "$(ls -A "$out_dir")" ]]; then
    echo "error: $out_dir is not empty; refusing to overwrite earlier results" >&2
    exit 1
fi
mkdir -p "$out_dir"
out_dir="$(cd "$out_dir" && pwd)"
partial="$out_dir/verification.csv.partial"
cd "$case_dir"

# Uncommitted changes under the case directory mean the commit alone does not
# describe what was built; record them.
tree_state="$(git status --porcelain -- . 2>/dev/null || echo unknown)"
{
    echo "started: $started"
    echo "command: scripts/verify-versions.sh $*"
    echo "commit: $commit"
    echo "tree: ${tree_state:-clean}"
    echo "rustc: $(rustc -V)"
    echo "cargo: $(cargo -V)"
    echo "os: $(uname -srm)"
    if [[ -r /etc/os-release ]]; then
        echo "distribution: $(. /etc/os-release && echo "${PRETTY_NAME:-unknown}")"
    fi
    if [[ -r /proc/cpuinfo ]]; then
        echo "cpu: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//')"
    fi
    echo "available threads: $(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN)"
    if [[ -r /proc/meminfo ]]; then
        echo "memory: $(grep -m1 MemTotal /proc/meminfo | awk '{print $2 " kB"}')"
    fi
} >"$out_dir/environment.txt"

declare -A bins=(
    [df55]="target/df55/release/deep-expression-planning"
    [df56]="target/df56/release/deep-expression-planning"
)

for feature in df55 df56; do
    echo "building $feature" >&2
    if ! cargo build --release --locked --quiet \
        --no-default-features --features "$feature" \
        --target-dir "target/$feature"; then
        echo "error: build failed for $feature; no measurements taken" >&2
        exit 1
    fi
done

header_written=false
run() {
    local feature="$1"
    shift
    echo "$feature $*" >&2
    local rows status=0
    rows="$("${bins[$feature]}" --format csv "$@")" || status=$?
    # 124 is a recorded timeout; anything else non-zero is a failure.
    if [[ $status -ne 0 && $status -ne 124 ]]; then
        echo "error: $feature $* exited with $status" >&2
        exit 1
    fi
    if [[ "$header_written" == false ]]; then
        printf '%s\n' "${rows%%$'\n'*}" >"$partial"
        header_written=true
    fi
    # Everything after the header line; no pipe, so pipefail cannot trip.
    if [[ "$rows" == *$'\n'* ]]; then
        printf '%s\n' "${rows#*$'\n'}" >>"$partial"
    fi
}

for feature in df55 df56; do
    # The reported workload: sorted and unsorted distinct over a growing depth.
    for input in sorted unsorted; do
        for depth in 25 50 100 200; do
            run "$feature" --depth "$depth" --input "$input" \
                --iterations 3 --warmup 1 --timeout-secs 300
        done
    done
    # Depth 500 reportedly times out on 56: one bounded run.
    run "$feature" --depth 500 --iterations 1 --warmup 0 --timeout-secs 120

    # Controls at depth 100.
    for mode in group-by order-by project; do
        run "$feature" --depth 100 --mode "$mode" --iterations 3 --warmup 1 --timeout-secs 120
    done
    run "$feature" --depth 100 --key-only --iterations 3 --warmup 1 --timeout-secs 120
    run "$feature" --depth 25 --projections 4 --retain --iterations 3 --warmup 1 --timeout-secs 120
    for partitions in 1 8; do
        run "$feature" --depth 100 --partitions "$partitions" \
            --iterations 3 --warmup 1 --timeout-secs 120
    done
done

mv "$partial" "$out_dir/verification.csv"
echo "finished: $(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$out_dir/environment.txt"
echo "wrote $out_dir/verification.csv" >&2
