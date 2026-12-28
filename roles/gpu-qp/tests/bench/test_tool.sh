#!/usr/bin/env bash
# The dispatcher (templates/gpu-qp.sh.j2) against a fake docker: a tree sent by qp-tree is tested in a folder of its own,
# container tests run one at a time, only failures and counts are printed, sync makes the checkout equal the tree, py, wait,
# log and info answer in one call.
#   bash tests/bench/test_tool.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$HERE/lib.sh"
setup_tree
QP_TREE=$HERE/../../../../scripts/gpu-qp/qp-tree
export TOOL_STATE=$T/state PATH="$HERE/bin-tool:$PATH"
export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
mkdir -p "$TOOL_STATE" "$T/gen" "$T/logs"

# The settings a deploy would render; every other variable becomes its own name.
sed -E -e 's/\{% (raw|endraw) %\}//g' \
  -e "/^LIB_MANIFEST=/,/override.yml'\$/c\\LIB_MANIFEST=\"\$(cd \"\$LIB\" \&\& sha256sum -- *)\"" \
  -e "s|\{\{ gpu_qp_home \}\}|$T|g; s|\{\{ gpu_qp_source_path \}\}|$T/src|; s|\{\{ gpu_qp_gen_path \}\}|$T/gen|" \
  -e "s|\{\{ gpu_qp_log_path \}\}|$T/logs|; s|\{\{ gpu_qp_bench_path \}\}|$T/bench|; s|\{\{ gpu_qp_lib_path \}\}|$LIB|" \
  -e "s|\{\{ gpu_qp_build_fingerprint_file \}\}|$T/built|; s|\{\{ gpu_qp_image_name \}\}|quantum-pipeline:gpu|" \
  -e "s|\{\{ gpu_qp_dev_image \}\}|quantum-pipeline:dev|; s|\{\{ gpu_qp_test_jobs \}\}|4|" \
  -e 's/\{\{ gpu_qp_([a-z_]+) \}\}/\1/g' "$HERE/../../templates/gpu-qp.sh.j2" > "$T/gpu-qp"
q() { bash "$T/gpu-qp" "$@"; }
runs() { find "$T/work" -maxdepth 1 -type d -name 'run-*' | sort; }
calls() { grep -cF -- "$1" "$TOOL_STATE/calls"; }

# The workstation repo, its worktree wt with uncommitted work, and the host checkout that has the repo as origin.
W=$T/ws
git init -q -b master "$W"
mkdir -p "$W/tests/ml" "$W/tests/integration" "$W/quantum_pipeline"
echo 'def test_a(): pass' > "$W/tests/ml/test_a.py"
echo 'pytestmark = [pytest.mark.integration]' > "$W/tests/integration/test_kafka.py"
echo lock1 > "$W/pdm.lock"
echo '*.secret' > "$W/.gitignore"
for f in pyproject.toml README.md LICENSE gone.py quantum_pipeline/a.py; do echo "$f" > "$W/$f"; done
git -C "$W" add -A && git -C "$W" commit -q -m one
rm -rf "$T/src"
git clone -q "$W" "$T/src"
git -C "$W" worktree add -q -b feat/x "$T/wt"
cd "$T/wt" || exit 1
echo changed > quantum_pipeline/a.py
echo new > "quantum_pipeline/new file.py"
echo hidden > my.secret
rm gone.py
OK='....  [100%]\n4 passed in 0.10s\n'
export TOOL_PYTEST=$OK TOOL_PYTEST_ONE='1 passed, 2 deselected in 3.20s\n'

# 1. qp-tree: what is on disk, nothing ignored, and the index stays as it was
before=$(sha256sum < "$(git rev-parse --git-dir)/index")
check "qp-tree: members" "$("$QP_TREE" | tar -tf - | LC_ALL=C sort | paste -sd'|' -)" \
  ".gitignore|.qp-tree|LICENSE|README.md|pdm.lock|pyproject.toml|quantum_pipeline/a.py|quantum_pipeline/new file.py|tests/integration/test_kafka.py|tests/ml/test_a.py"
check "qp-tree: names the tree" "$("$QP_TREE" | tar -xOf - .qp-tree | paste -sd' ' - | sed -E 's/base=[0-9a-f]{40}/base=SHA/')" \
  "name=wt base=SHA branch=feat/x changed=3"
check "qp-tree: index untouched" "$(sha256sum < "$(git rev-parse --git-dir)/index")" "$before"

# 2. a call without a tree never falls back to the host checkout
out=$(q test tests/ml < /dev/null 2>&1); rc=$?
check "test without a tree: rc" "$rc" "2"
check "test without a tree: names the call" "$(grep -c "ssh gpu 'gpu-qp test ...' < <(qp-tree)" <<< "$out")" "1"
out=$("$QP_TREE" | head -c 4000 | q test 2>&1); rc=$?
check "test with a cut-off tree: rc" "$rc $(grep -c 'cut off' <<< "$out")" "1 1"
check "neither ran a container" "$(calls 'run --rm')" "0"
check "neither left a folder" "$(runs | wc -l)" "0"

# 3. tests that pass: one line; the dev image is built once; the run has its own folder with the sent files
out=$(q test tests/ml < <("$QP_TREE") 2> "$T/err"); rc=$?
check "test: passes" "$rc" "0"
check "test: one line" "$(sed -E 's/ in 0m[0-9]+s - /|/; s/@[0-9a-f]{7}//; s/ - log: .*//' <<< "$out")" "4 passed, 0 failed|wt feat/x + 3 changed files"
check "test: parallel, without the container tests" "$(calls "-m pytest --tb=short --no-header -n 4 tests/ml -m not integration")" "1"
check "test: no container tests in tests/ml" "$(calls '-n 0')" "0"
check "test: builds the dev image" "$(calls 'build --progress=plain')" "1"
R1=$(runs)
check "test: the tree is in the folder" "$(cat "$R1/quantum_pipeline/a.py" "$R1/quantum_pipeline/new file.py" | paste -sd' ' -)" "changed new"
check "test: deleted and ignored files are not" "$(find "$R1" -name gone.py -o -name '*.secret' | wc -l)" "0"
check "test: the checkout is untouched" "$(git -C "$T/src" status --porcelain | wc -l) $(git -C "$T/src" rev-parse --abbrev-ref HEAD)" "0 master"

# 4. container tests: a second pytest, one at a time, with the docker socket; only there
q test -k 'a or b' -m 'not slow' < <("$QP_TREE") > /dev/null 2>&1
check "container tests: one at a time" "$(calls "-m (not slow) and integration -n 0")" "1"
check "container tests: the parallel part leaves them out" "$(calls "-n 4 -k a or b -m (not slow) and not integration")" "1"
check "container tests: only they get the socket" "$(calls /var/run/docker.sock:/var/run/docker.sock)" "1"
check "container tests: counted" "$(q log test | tail -n 1 | cut -d' ' -f1-4)" "5 passed, 0 failed"
check "test: the dev image is reused" "$(calls 'build --progress=plain')" "1"

# 5. tests that fail: tracebacks, ids and counts, no progress dots
FAIL='.F..  [100%]\n=================================== FAILURES ===================================\n____ test_a ____\n[gw1] linux\ntests/ml/test_a.py:3: in test_a\n    assert 1 == 2\nE   assert 1 == 2\n=========================== short test summary info ============================\nSKIPPED [1] tests/x.py:3: no java\nFAILED tests/ml/test_a.py::test_a - assert 1 == 2\n1 failed, 3 passed, 1 skipped in 0.20s\n'
out=$(TOOL_PYTEST=$FAIL TOOL_RC=1 q test tests/ml < <("$QP_TREE") 2> /dev/null); rc=$?
check "failure: rc" "$rc" "1"
check "failure: traceback, id and counts" "$(sed -E 's/ in 0m.*//' <<< "$out" | paste -sd'|' -)" \
  '____ test_a ____|[gw1] linux|tests/ml/test_a.py:3: in test_a|    assert 1 == 2|E   assert 1 == 2|FAILED tests/ml/test_a.py::test_a - assert 1 == 2|3 passed, 1 failed, 1 skipped'
check "failure: log test repeats the report" "$(q log test | tail -n +2)" "$out"
BIG="=================================== FAILURES ===================================\n$(seq -f 'line %g' 300 | paste -sd'~' - | sed 's/~/\\n/g')\n=========================== short test summary info ============================\nFAILED x::y - z\n1 failed in 1.00s\n"
check "failure: 80 traceback lines at most" "$(TOOL_PYTEST=$BIG TOOL_RC=1 q test tests/ml < <("$QP_TREE") 2> /dev/null | sed -n '80,82p' | paste -sd'|' -)" "line 80|... 220 more lines in the log|FAILED x::y - z"
check "container test fails: rc" "$(TOOL_RC_ONE=1 q test < <("$QP_TREE") > /dev/null 2>&1; echo $?)" "1"
check "nothing selected: rc and message" "$(TOOL_PYTEST='no tests ran in 0.01s\n' TOOL_RC=5 q test tests/ml -k zz < <("$QP_TREE") 2> /dev/null | head -n 1)" "no test matches: tests/ml -k zz"
check "wrong pytest option: rc" "$(TOOL_PYTEST='ERROR: unrecognized arguments: --nope\n' TOOL_RC=4 q test --nope < <("$QP_TREE") > /dev/null 2>&1; echo $?)" "2"
check "durations: shown when asked for" "$(TOOL_PYTEST='....\n===== slowest 1 durations =====\n1.63s call     tests/ml/test_a.py::test_a\n4 passed in 2.00s\n' q test tests/ml --durations=1 < <("$QP_TREE") 2> /dev/null | head -n 1)" "1.63s call     tests/ml/test_a.py::test_a"

# 6. folders: one per run, the five newest stay, the folder of a live run always does
sleep 60 & LIVE=$!
mkdir "$T/work/run-20200101T000000Z-$LIVE"
q test tests/ml < <("$QP_TREE") > /dev/null 2>&1
check "folders: five and the live one" "$(runs | wc -l) $(runs | grep -c -- "-$LIVE$")" "6 1"
kill "$LIVE"

# 7. dev images: one per lock file, the two newest stay
for n in 2 3; do echo "lock$n" > pdm.lock; q test tests/ml < <("$QP_TREE") > /dev/null 2>&1; done
git checkout -q pdm.lock
check "dev images: built per lock" "$(calls 'build --progress=plain')" "3"
check "dev images: two kept" "$(cut -d' ' -f1 "$TOOL_STATE/images" | paste -sd' ' -)" "img2 img3"

# 8. gate: a line per step, the output of the failed one, history at the base commit
out=$(TOOL_FAIL=mypy q gate < <("$QP_TREE") 2> /dev/null); rc=$?
check "gate: rc" "$rc" "1"
check "gate: steps" "$(sed -E 's/ \(?(in )?0m[0-9]+s\)?.*//' <<< "$out" | paste -sd'|' -)" \
  "ruff ok|format ok|mypy FAILED (rc 1)|    the mypy output|tests ok: 4 passed, 0 failed|docs ok|gate FAILED at mypy"
check "gate: history at the base commit" "$(git -C "$(runs | tail -n 1)" rev-parse HEAD)" "$(git rev-parse HEAD)"
check "gate: log gate repeats the report" "$(q log gate | tail -n +2)" "$out"

# 9. py: environment, arguments, the tree of the last test
check "py: NAME=VALUE and arguments" "$(echo 'import os, sys; print(os.environ["SEED"], sys.argv[1:])' | q py - SEED=4 -- --n 3 2> /dev/null)" "4 ['--n', '3']"
check "py: no empty folder stays" "$(find "$T/gen" -name 'py-*' | wc -l)" "0"
echo 'print(1)' | q py --in last > /dev/null 2>&1
check "py --in last: the tested tree, its dev image" "$(calls "$(runs | tail -n 1):/src:ro") $(tail -n 1 "$TOOL_STATE/calls" | grep -c -- '--entrypoint python img')" "1 1"
check "py --in: unknown folder" "$(echo | q py --in nope 2>&1 | cut -c1-28)" "[FAIL] no run folder nope in"

# 10. detached: the tree is stored for the job; wait needs no kind and brings the result
out=$(q test --detach tests/ml < <("$QP_TREE") 2>&1)
check "detach: says what to call" "$(grep -c 'gpu-qp wait test' <<< "$out")" "1"
out=$(q wait); rc=$?
check "wait: returns at the end with the result" "$rc $(grep -c '^test: finished ok in .*4 passed, 0 failed' <<< "$out")" "0 1"
TOOL_PYTEST=$FAIL TOOL_RC=1 q test --detach tests/ml < <("$QP_TREE") > /dev/null 2>&1
out=$(q wait test); rc=$?
check "wait: a failure comes with its report" "$rc $(grep -c '^FAILED tests/ml/test_a.py::test_a' <<< "$out")" "1 1"
check "detach without a tree: rc" "$(q test --detach < /dev/null > /dev/null 2>&1; echo $?)" "2"
date +%s > "$T/jobs/build.start"; sleep 30 & echo $! > "$T/jobs/build.pid"
check "wait --for 0: still running" "$(q wait --for 0 > /dev/null; echo $?)" "3"
kill "$(cat "$T/jobs/build.pid")"; rm -f "$T/jobs/build".*

# 11. sync: the checkout becomes the tree, the revision follows the content
echo keep > "$T/src/my.secret"; echo stray > "$T/src/stray.py"
out=$(q sync < <("$QP_TREE") 2>&1); rc=$?
check "sync: rc" "$rc" "0"
check "sync: same content as the worktree" "$(diff -r -x .git -x my.secret "$T/wt" "$T/src" && echo same)" "same"
check "sync: ignored files survive" "$(cat "$T/src/my.secret")" "keep"
check "sync: branch and base" "$(git -C "$T/src" rev-parse --abbrev-ref HEAD) $(git -C "$T/src" rev-parse HEAD)" "feat/x $(git rev-parse HEAD)"
m1=$(cat "$T/src/.git/gpu-qp-patch")
q sync < <("$QP_TREE") > /dev/null 2>&1
check "sync: the same tree is the same revision" "$(cat "$T/src/.git/gpu-qp-patch")" "$m1"
git stash -q -u
q sync < <("$QP_TREE") > /dev/null 2>&1
check "sync: a clean tree carries no marker" "$([ -e "$T/src/.git/gpu-qp-patch" ] && echo marker || echo none) $(git -C "$T/src" status --porcelain | wc -l)" "none 0"
git stash pop -q
out=$("$QP_TREE" | head -c 4000 | q sync 2>&1); rc=$?
check "sync: a cut-off tree changes nothing" "$rc $(git -C "$T/src" status --porcelain | wc -l)" "1 0"

# 12. matrix: the counts and what did not pass; the log of one case
printf 'id\tgroup\tmolecule\targs\texpect_exit\texpect_substr\test_s\tnote\nc1\tg\tH2\t--x\t0\t\t1\t\nc2\tg\tH2\t--y\t0\t\t1\t\n' > "$T/matrix-cases.tsv"
cat > "$T/qpcase.sh" << 'EOF'
echo "Error: case ${1##*/}" > "$1"
case "$1" in *c2.log) echo "exit=1 secs=2" ;; *) echo "exit=0 secs=1" ;; esac
EOF
cp "$HERE/../../files/matrix.py" "$T/matrix.py"
out=$(q matrix 2> /dev/null); rc=$?
check "matrix: rc" "$rc" "1"
check "matrix: counts and the failed case only" "$(grep -E '^[0-9]+ cases|^  (fail|pass)' <<< "$out" | tr -s ' ' | paste -sd'|' -)" "3 cases: 2 pass, 1 fail, 0 env, 0 info| fail c2 exit=1 2s exit 1 instead of 0|Error: case c2.log"
check "log matrix: the same rows" "$(q log matrix | grep -c '^  fail  c2 ')" "1"
check "log matrix CASE: its log" "$(q log matrix c2 | tail -n 1)" "Error: case c2.log"
gap='{"missing": ["--new-flag"], "cases": {}}'
check "matrix: an option without a case fails the full matrix" "$(TOOL_FACTS=$gap q matrix 2> /dev/null | tr -s ' ' | grep -c '^ fail every-option .*no case uses: --new-flag')" "1"
out=$(TOOL_FACTS=$gap q matrix --only c1 2> /dev/null); rc=$?
check "matrix: a chosen case only mentions it" "$rc $(grep -c '^note: no case uses: --new-flag' <<< "$out")" "0 1"
sed -i $'s/^c2\\tg\\t/c2\\tother\\t/' "$T/matrix-cases.tsv"
out=$(q matrix --jobs 2 2> /dev/null); rc=$?
check "matrix --jobs: two groups side by side, one result" "$rc $(grep -E '^[0-9]+ cases' <<< "$out")" "1 3 cases: 2 pass, 1 fail, 0 env, 0 info"
check "matrix --jobs: the log of a case is found" "$(q log matrix c2 | tail -n 1)" "Error: case c2.log"
check "matrix --jobs: an option without a case" "$(TOOL_FACTS=$gap q matrix --jobs 2 2> /dev/null | grep -c 'no case uses: --new-flag')" "1"
q matrix --jobs 2 --only c1 > /dev/null 2>&1; check "matrix --jobs: not with --only" "$?" "2"
q matrix --jobs 2 --group nosuch > /dev/null 2>&1; check "matrix --jobs: unknown group" "$?" "2"
check "log matrix CASE: unknown" "$(q log matrix c9 2>&1 | grep -c 'no case c9')" "1"

# 12b. pythons: the versions of the classifiers, the installed wheel, a line per version
printf 'classifiers = [\n    "Programming Language :: Python :: 3",\n    "Programming Language :: Python :: 3.10",\n    "Programming Language :: Python :: 3.14",\n]\n' >> pyproject.toml
out=$("$QP_TREE" | q pythons 2> /dev/null); rc=$?
check "pythons: every offered version" "$rc $(grep -c '^Python 3.1[04]-locked *ok *7 passed, 0 failed .* qiskit 2.6.3, numpy 2.5.5$' <<< "$out")" "0 2"
check "pythons: old lock for 3.10, new one for 3.14" "$(grep -oE 'RUN=3.1[04]-locked -e CONSTRAINTS=[^ ]*' "$TOOL_STATE/calls" | sort -u | paste -sd'|' -)" "RUN=3.10-locked -e CONSTRAINTS=/work/.wheel/pdm.py310.lock.txt|RUN=3.14-locked -e CONSTRAINTS=/work/.wheel/pdm.lock.txt"
out=$("$QP_TREE" | q pythons --newest 3.14 2> /dev/null); rc=$?
check "pythons --newest: one version, no constraints" "$rc $(grep -c '^Python 3.14-newest' <<< "$out") $(grep -c 'RUN=3.14-newest -e CONSTRAINTS= ' "$TOOL_STATE/calls")" "0 1 1"
out=$("$QP_TREE" | TOOL_PY_FAIL=3.10-locked q pythons 2> /dev/null); rc=$?
check "pythons: a failure is named, rc 1" "$rc $(grep -c '^Python 3.10-locked *FAILED *6 passed, 1 failed' <<< "$out") $(grep -c '^FAILED tests/test_x.py::test_y' <<< "$out")" "1 1 1"
out=$("$QP_TREE" | TOOL_PY_SILENT=3.14-locked q pythons 2> /dev/null); rc=$?
check "pythons: tests that never ran are a failure" "$rc $(grep -c '^Python 3.14-locked *FAILED' <<< "$out")" "1 1"
"$QP_TREE" | q pythons 2.7 > /dev/null 2>&1; check "pythons: not a version" "$?" "2"

# 12c. matrix --cpu: the CPU image, without the GPU cases
printf 'c3\tg\tH2\t--gpu --z\t0\t\t1\t\n' >> "$T/matrix-cases.tsv"
# shellcheck disable=SC2016  # expands when the fake qpcase runs
echo 'echo "image=${QPCASE_CPU_IMAGE:-none}" > "$1"; echo "exit=0 secs=1"' > "$T/qpcase.sh"
out=$(q matrix --cpu 2> /dev/null); rc=$?
check "matrix --cpu: no GPU case, no option check" "$rc $(grep -E '^[0-9]+ cases' <<< "$out")" "0 2 cases: 2 pass, 0 fail, 0 env, 0 info"
check "matrix --cpu: the CPU image" "$(q log matrix c1 | tail -n 1)" "image=quantum-pipeline:cpu-verify"
q matrix > /dev/null 2>&1; check "matrix: the service's own image" "$(q log matrix c1 | tail -n 1)" "image=none"
q matrix --jobs 2 > /dev/null 2>&1; check "matrix --jobs: the log shows all shares" "$(q log matrix | grep -E '^[0-9]+ cases')" "4 cases: 4 pass, 0 fail, 0 env, 0 info"

# 12d. verify: the steps in order, a table, kept results and what changed
printf 'id\tgroup\tmolecule\targs\texpect_exit\texpect_substr\test_s\tnote\nc1\texact\tH2\t--x\t0\t\t1\t\nc2\tinput\tH2\t--x\t0\t\t1\t\nc3\tio\tH2\t--x\t0\t\t1\t\nc4\tconfig\tH2\t--x\t0\t\t1\t\nc5\tcross\tH2\t--x\t0\t\t1\t\n' > "$T/matrix-cases.tsv"
out=$("$QP_TREE" | q verify 2> /dev/null); rc=$?
check "verify: a failed build only drops what needs the image" "$rc $(sed -n '/^=== result/,$p' <<< "$out" | grep -cE '^  (check|matrix --force --jobs 3|matrix --force --cpu .*) +skipped')" "1 3"
sleep 1 # a result folder is named after the second it starts in
mkdir docker; echo "FROM scratch" | tee docker/Dockerfile.cpu > docker/Dockerfile.gpu
out=$("$QP_TREE" | q verify 2> /dev/null); rc=$?
check "verify: steps in order" "$(grep '^=== ' <<< "$out" | paste -sd'|' -)" "=== gate|=== test|=== pythons|=== pythons --newest|=== sync --build|=== check|=== matrix --force --jobs 3|=== build --cpu|=== matrix --force --cpu --jobs 3 --group exact --group cross --group input --group io --group config|=== result"
new=$(find "$T/verify" -mindepth 1 -maxdepth 1 -name '2*' | sort | tail -n 1)
check "verify: results are kept" "$(find "$new" -maxdepth 1 \( -name '*.tsv' -o -name result.txt \) -printf '%f\n' | sort | paste -sd' ' -) $(grep -c . "$new/pythons.tsv")" "matrix-cpu.tsv matrix.tsv pythons.tsv result.txt steps.tsv 5"
check "verify: compared with the run before" "$(grep -c '^compared with 2.*: [0-9]* changes' <<< "$out") $(grep -c '^  sync --build: result FAILED -> ok' <<< "$out")" "1 1"
check "log verify: the table again" "$(q log verify | grep -c '^verify ')" "1"
check "verify: no stored tree is left" "$(find "$T/verify" -name tree.tar | wc -l)" "0"
q verify < /dev/null > /dev/null 2>&1; check "verify: without a tree" "$?" "2"

# 13. info names what others run; removed commands point at their successor
out=$(TOOL_PS=$'ml-kafka (Up 2 hours)\nqpa-garage (Up 1 hour)\ngpu-qp-nvidia-gpu-exporter-1 (Up 3 days)' q info)
check "info: other containers" "$(grep '^others:' <<< "$out")" "others:   qpa-garage (Up 1 hour)"
check "info: newest test folder" "$(grep -c "^test runs: .* newest $(basename "$(runs | tail -n 1)")" <<< "$out")" "1"
for pair in patch:sync bench:py; do
  check "${pair%:*} is gone" "$(q "${pair%:*}" 2>&1 | head -n 1)" "gpu-qp: unknown command: ${pair%:*} (did you mean: gpu-qp ${pair#*:}?)"
done
read -r -a all < <(sed -n 's/^COMMANDS="\(.*\)"$/\1/p' "$T/gpu-qp")
check "every command has a synopsis and a help text" "$(for c in "${all[@]}"; do [ "$(q help "$c" 2> /dev/null | wc -l)" -ge 4 ] || echo "$c"; done)" ""

cd /
finish
