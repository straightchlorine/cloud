#!/usr/bin/env bash
# qpcase.sh (the matrix case runner) against a fake docker: the timeout path leaves no container behind, a case
# that ends normally leaves none either, the thesis file is mounted only for the cases that use it, and
# @CFG@ becomes the path of the configuration an earlier case dumped.
#   bash tests/bench/test_qpcase.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$HERE/lib.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"; pkill -f "$T" 2> /dev/null' EXIT
export CASE_STATE=$T/state
mkdir -p "$CASE_STATE/c" "$T/src/data" "$T/work"
: > "$T/src/data/molecules.thesis.json"
sed "s|{{ gpu_qp_home }}|$T|; s|{{ gpu_qp_source_path }}|$T/src|" "$HERE/../../templates/qpcase.sh.j2" > "$T/qpcase.sh"
export PATH="$HERE/bin-case:$PATH"
run() { bash "$T/qpcase.sh" "$@" 2> /dev/null; }
left() { find "$CASE_STATE/c" -type f | wc -l | tr -d ' '; }

# 1. a case that ends normally: its container is gone
M=$T/work/matrix-t1
mkdir -p "$M"
check "normal: exit and no container" "$(run "$M/a.log" "$M/a" H2 --max-steps 3 | cut -d' ' -f1) $(left)" "exit=0 0"
check "normal: the container has a deterministic name" "$(grep -c -- '--name gpu-qp-case-matrix-t1-a ' "$CASE_STATE/calls")" "1"
check "normal: H2 mounts no thesis file" "$(grep -c 'molecules.thesis.json' "$CASE_STATE/calls")" "0"

# 2. a case that hits its limit: exit 124, the container is stopped and removed, the log says so
out=$(CASE_HANG=1 GPU_QP_CASE_TIMEOUT=2 run "$M/b.log" "$M/b" H2 --max-steps 3)
check "timeout: exit 124" "$(cut -d' ' -f1 <<< "$out")" "exit=124"
check "timeout: no container left" "$(left)" "0"
check "timeout: the log names the limit and the container" "$(grep -c 'hit its 2 s limit; container gpu-qp-case-matrix-t1-b stopped' "$M/b.log")" "1"

# 3. the runner itself is terminated while a case hangs: the container goes too
(CASE_HANG=1 GPU_QP_CASE_TIMEOUT=30 bash "$T/qpcase.sh" "$M/c.log" "$M/c" H2 > /dev/null 2>&1 & echo $! > "$T/pid")
for _ in $(seq 20); do [ -e "$CASE_STATE/c/gpu-qp-case-matrix-t1-c" ] && break; sleep 0.2; done
check "term: the container exists while the case runs" "$(left)" "1"
kill -TERM "$(cat "$T/pid")"
for _ in $(seq 20); do [ "$(left)" = 0 ] && break; sleep 0.2; done
check "term: no container left" "$(left)" "0"

# 4. the thesis file is mounted at /thesis/ for BeH2 and NH3 only
run "$M/d.log" "$M/d" BeH2 --max-steps 3 > /dev/null
check "BeH2: thesis file mounted outside data/" "$(grep -c -- "$T/src/data/molecules.thesis.json:/thesis/molecules.thesis.json:ro" "$CASE_STATE/calls")" "1"
check "BeH2: selected through /thesis/" "$(grep -c -- '-f /thesis/molecules.thesis.json --molecule-index 3' "$CASE_STATE/calls")" "1"

# 5. @CFG@ is the path, inside the container, of the configuration the needed case dumped
mkdir -p "$M/e0/run_configs"
echo '{}' > "$M/e0/run_configs/x-sto3g.json"
QPCASE_NEEDS_DIR="$M/e0" run "$M/e.log" "$M/e" H2 --load @CFG@ > /dev/null
check "needs: @CFG@ replaced" "$(grep -c -- '--load /usr/src/quantum_pipeline/run_configs/x-sto3g.json' "$CASE_STATE/calls")" "1"
check "needs: the file is copied into the case" "$(ls "$M/e/run_configs")" "x-sto3g.json"
check "needs: nothing to load" "$(QPCASE_NEEDS_DIR="$M/none" run "$M/f.log" "$M/f" H2 --load @CFG@ | cut -d' ' -f1)" "exit=98"

finish
