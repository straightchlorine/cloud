#!/usr/bin/env bash
# The usage side of cli.sh: per-command synopsis, errors that name the wrong argument and the closest
# valid one, runs NAME, and the internal _closest and _synopsis the dispatcher uses.
#   bash tests/bench/test_help.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$HERE/lib.sh"
setup_tree
B=$T/bench
mkdir -p "$B/a" "$B/b"
echo S > "$B/a/phases"
echo S > "$B/b/phases"

refused() { local err rc; err=$("$@" 2>&1 > /dev/null); rc=$?; echo "rc=$rc ${err//$'\n'/ }"; }

# 1. runs NAME
check "runs: header and every run" "$(cli runs | cut -f1 | paste -sd' ' -)" "NAME a b"
check "runs a: header and that row" "$(cli runs a | cut -f1 | paste -sd' ' -)" "NAME a"
check "runs nope: rc and the known runs" "$(refused cli runs nope)" "rc=2 unknown run: nope (known: a b)"
check "runs a b: one name at most" "$(refused cli runs a b | cut -c1-4)" "rc=2"

# 2. the synopsis of the command asked about, not of every command
check "synopsis: start" "$(cli _synopsis start | cut -c1-15)" "gpu-qp start  ("
check "synopsis: stop has two lines" "$(cli _synopsis stop | wc -l | tr -d ' ')" "2"
check "synopsis: no command lists all" "$(cli _synopsis | wc -l | tr -d ' ')" "10"

# 3. an unknown or incomplete argument: the message, the command's usage line, the pointer, rc 2
out=$(cli start --chek 2>&1); rc=$?
check "start --chek: rc" "$rc" "2"
check "start --chek: names the argument and the nearest option" "$(sed -n 1p <<< "$out")" "gpu-qp start: unknown argument: --chek (did you mean --check?)"
check "start --chek: only start's usage line" "$(grep -c '^usage: gpu-qp start' <<< "$out") $(grep -c 'gpu-qp stop' <<< "$out")" "1 0"
check "start --chek: points at the full text" "$(tail -n 1 <<< "$out")" "full text: gpu-qp help start"
check "start: needs a run" "$(refused cli start | sed 's/ usage:.*//')" "rc=2 gpu-qp start: needs --run NAME (or --check for the preflight only)"
check "stop --now --cancel" "$(refused cli stop --now --cancel | sed 's/ usage:.*//')" "rc=2 gpu-qp stop: --now, --by and --cancel exclude each other"
check "fetch --run: needs a name" "$(refused cli fetch --run | sed 's/ usage:.*//')" "rc=2 gpu-qp fetch: --run needs a run name"
check "resume --dry: prefix of --dry-run" "$(refused cli resume --dry | sed 's/ usage:.*//')" "rc=2 gpu-qp resume: unknown argument: --dry (did you mean --dry-run?)"
check "status --hots" "$(refused cli status --hots | sed 's/ options:.*//')" "rc=2 gpu-qp status: unknown option: --hots (did you mean --host?)"
check "no command: usage lists every command" "$(cli 2>&1 | grep -c '^ \{7\}gpu-qp \|^usage: gpu-qp ')" "10"

# 4. -h on a command prints its synopsis on stdout with rc 0 (the dispatcher prints the full text itself)
check "start -h" "$(cli start -h 2> /dev/null | grep -c 'gpu-qp start')" "1"
check "start -h: rc" "$(
  cli start -h > /dev/null 2>&1
  echo $?
)" "0"

# 5. _closest
check "closest: a typo" "$(cli _closest biuld build bench scan)" "build"
check "closest: a prefix" "$(cli _closest sta build status start)" "status"
check "closest: nothing near" "$(cli _closest zzzzzz build bench scan)" ""

finish
