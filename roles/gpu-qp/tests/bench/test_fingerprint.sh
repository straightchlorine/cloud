#!/usr/bin/env bash
# fingerprint and the preflight `other-stack` row against the fake docker.
#   bash tests/bench/test_fingerprint.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$HERE/lib.sh"
setup_tree

B=$T/bench
unset FAKE_MODE FAKE_RELEASE FAKE_PS FAKE_INFO FAKE_STACK FAKE_FAIL_CELL FAKE_PROJECTS
refused() { local err rc; err=$("$@" 2>&1 > /dev/null); rc=$?; echo "rc=$rc ${err//$'\n'/ }"; }
tree_sum() { (cd "$T" && find . -type f ! -name fake.log -print0 | sort -z | xargs -0 sha256sum | sha256sum); }
index_id() { echo "$(sha256sum < "$T/src/.git/index") $(stat -c %Y.%y "$T/src/.git/index")"; }

# 1. fingerprint: stable, read-only, blind to the dev images, sensitive to the bench. The checkout is
# a real git repo, with a tracked file touched so that a plain `git status` would rewrite the index.
git -C "$T/src" init -q
echo compose > "$T/src/compose/docker-compose.ml.yaml"
git -C "$T/src" add -A
git -C "$T/src" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q -m init
touch -d '2001-01-01' "$T/src/compose/docker-compose.ml.yaml"
export FAKE_IMAGES=$'quantum-pipeline:cpu sha256:aaa\nquantum-pipeline:gpu sha256:bbb'
export FAKE_IDS=abc
export FAKE_INSPECT='ml /ml-kafka sha256:kkk running 2026-10-01T00:00:00Z h1 map[9092/tcp:[{0.0.0.0 9092}]]'
export FAKE_VOLUMES=quantum-ml-data
export FAKE_NETWORKS='n1 quantum-ml-network'
idx=$(index_id)
cli fingerprint > "$T/fp1"
check "fingerprint: leaves .git/index untouched" "$(index_id)" "$idx"
git -C "$T/src" status --short > /dev/null
check "fingerprint: (a plain git status does rewrite it)" "$([ "$(index_id)" != "$idx" ] && echo yes || echo no)" "yes"
touch -d '2001-01-02' "$T/src/compose/docker-compose.ml.yaml"
before=$(tree_sum)
fp2=$(cli fingerprint)
check "fingerprint: stable" "$([ "$fp2" = "$(cat "$T/fp1")" ] && echo same || echo differ)" "same"
check "fingerprint: sections" "$(awk '{printf "%s ", $1}' "$T/fp1")" "checkout images containers volumes networks gpuqp bench host FINGERPRINT "
check "fingerprint: 16 hex per line" "$(grep -cE '^[a-zA-Z]+ +[0-9a-f]{16}$' "$T/fp1")" "9"
check "fingerprint: writes nothing" "$(tree_sum)" "$before"
check "fingerprint: no arguments" "$(refused cli fingerprint --against x | cut -c1-4)" "rc=2"
changed() { diff "$T/fp1" <(cli fingerprint) | grep '^>' | awk '{print $2}' | paste -sd' ' -; }

export FAKE_IMAGES=$'quantum-pipeline:cpu sha256:aaa\nquantum-pipeline:gpu sha256:ccc'
check "diff: image id changed" "$(changed)" "images FINGERPRINT"
export FAKE_IMAGES=$'quantum-pipeline:cpu sha256:aaa\nquantum-pipeline:gpu sha256:bbb'
export FAKE_INSPECT='ml /ml-kafka sha256:kkk running 2026-10-01T00:00:00Z h1 map[9093/tcp:[{0.0.0.0 9093}]]'
check "diff: published port changed" "$(changed)" "containers FINGERPRINT"
export FAKE_INSPECT='ml /ml-kafka sha256:kkk running 2026-10-01T00:00:00Z h1 map[9092/tcp:[{0.0.0.0 9092}]]'

# the dev image of `gpu-qp test` is test scaffolding, not part of the benchmark environment
export FAKE_IMAGES+=$'\nquantum-pipeline:dev-0123456789abcdef sha256:ddd'
check "fingerprint: dev images are invisible" "$(changed)" ""
mkdir -p "$B/t/lib"
: > "$B/t/lib/override.yml"
check "fingerprint: a run's lib shows in bench" "$(changed)" "bench FINGERPRINT"

# 2. the preflight other-stack row: anything but the ML stack and this tool's own compose project
pre() { cli start --check; }
check "other-stack row: none" "$(FAKE_PROJECTS=$'ml\n'"$(basename "$T")" pre | grep -c '^ok.other-stack.none')" "1"
check "other-stack row: a scratch stack" "$(FAKE_PROJECTS=$'ml\nqpaudit\nqpaudit' pre | grep '^FAIL.other-stack.')" $'FAIL\tother-stack\trunning: qpaudit'
check "other-stack row: rc" "$(FAKE_PROJECTS=qpaudit pre > /dev/null; echo $?)" "1"
check "other-stack row: start refuses" "$(FAKE_PROJECTS=qpaudit refused cli start --run s1 S | cut -c1-4)" "rc=1"
check "other-stack row: start creates nothing" "$([ -e "$B/s1" ] && echo yes || echo no)" "no"

finish
