#!/usr/bin/env bash
# bash scripts/gpu-qp/ship.sh [--check] [--build] [HOST|-]      (run in the quantum-pipeline repo root)
#
# Workstation side of `gpu-qp sync`: packs the current checkout (base commit + every change in
# the working tree, untracked files included, binaries included) into one bundle and pipes it
# to `gpu-qp sync` on HOST (default: gpu). With `-` as HOST the bundle goes to stdout instead,
# for `ssh gpu 'gpu-qp sync' < bundle` or for keeping a copy next to a run's evidence.
#
# The base commit only has to exist on the workstation: the host's origin is this repository,
# so unpushed commits are reachable. It is one local command that runs the ssh itself, so the
# workstation shell hook that only lets commands starting with `ssh gpu` through never sees it.
#
# --check   dry run: the host says whether the bundle would apply (gpu-qp sync --check); nothing changes
# --build   rebuild the GPU image right after applying and wait for it (gpu-qp build, 1 to 40 min: a tool
#           call is cut off at 2 min). For anything but a warm rebuild ship without it, then on the host:
#           gpu-qp build --detach ; gpu-qp wait build
# Success prints "[OK] synced ..." and the next step (gpu-qp check). Exit: 0 done, 1 the host refused
# (e.g. a benchmark run holds it), 2 wrong usage.
set -euo pipefail

build=""
check=""
host="gpu"
for arg in "$@"; do
  case "$arg" in
    --build) build="--build" ;;
    --check) check="--check" ;;
    -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -) host="-" ;;
    -*) echo "gpu-qp-ship: unknown option $arg (see --help)" >&2; exit 2 ;;
    *) host="$arg" ;;
  esac
done

git rev-parse --show-toplevel >/dev/null 2>&1 || { echo "gpu-qp-ship: not inside a git checkout" >&2; exit 2; }
cd "$(git rev-parse --show-toplevel)"

# Intent-to-add makes untracked files appear in `git diff HEAD`; undone on exit, whatever happens.
mapfile -t untracked < <(git ls-files --others --exclude-standard)
if [ "${#untracked[@]}" -gt 0 ]; then
  git add -N -- "${untracked[@]}"
  trap 'git reset -q -- "${untracked[@]}"' EXIT
fi

base=$(git rev-parse HEAD)
branch=$(git rev-parse --abbrev-ref HEAD)
diff=$(mktemp)
trap 'rm -f "$diff"; [ "${#untracked[@]}" -eq 0 ] || git reset -q -- "${untracked[@]}"' EXIT
git diff --binary HEAD >"$diff"
files=$(grep -c '^diff --git' "$diff" || true)
digest=$(sha256sum <"$diff" | cut -c1-12)

bundle() {
  echo "# gpu-qp-sync base=${base} branch=${branch} files=${files} sha256=${digest} host=$(hostname) at=$(date -u +%FT%TZ)"
  cat "$diff"
}

echo "gpu-qp-ship: ${branch}@${base:0:7} + ${files} changed file(s) (${digest})" >&2
# The remote command is a literal, so nothing expands on either side by accident.
if [ "$host" = "-" ]; then
  bundle
elif [ -n "$check" ]; then
  bundle | ssh "$host" 'gpu-qp sync --check'
elif [ -n "$build" ]; then
  bundle | ssh "$host" 'gpu-qp sync --build'
else
  bundle | ssh "$host" 'gpu-qp sync'
fi
