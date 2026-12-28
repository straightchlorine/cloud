#!/usr/bin/env bash
# The checks of `gpu-qp matrix` (files/matrix.py) on made-up logs, and the shape of the real case file.
# Needs no Docker and no PySCF: the reference energies are given here.
#   bash tests/bench/test_matrix.sh
set -u
. "$(dirname "$0")/lib.sh"
setup_tree
M=$HERE/../../files/matrix.py
CASES=$HERE/../../files/matrix-cases.tsv

cat > "$T/facts.json" << 'EOF'
{"missing": [], "cases": {
  "exact":   {"energies": [[-1.1167593, -1.1372838]], "shots": null, "noise": false, "max_steps": 30, "max_evaluations": 40},
  "large":   {"energies": [[-1.1167593, null]], "shots": null, "noise": false, "max_steps": null, "max_evaluations": null},
  "sampled": {"energies": [[-1.1167593, -1.1372838]], "shots": 1600, "noise": false, "max_steps": 30, "max_evaluations": 40},
  "two":     {"energies": [[-1.1167593, -1.1372838], [-7.8618648, -7.8820966]], "shots": null, "noise": false, "max_steps": null, "max_evaluations": null}}}
EOF

# run_log FILE HF BEST TOTAL [EVALUATIONS STEPS CORE EXACT]
run_log() {
  printf 'x - INFO - HF reference energy: %s Ha\nx - INFO - Exact energy: %s\nx - INFO - VQE completed %s evaluations over %s steps:\nx - INFO -   Best energy: %s Ha (evaluation 3)\nx - INFO -   Total energy (electronic + nuclear repulsion%s): %s Ha\n' \
    "$2" "${8:--1.137284 Ha}" "${5:-33}" "${6:-30}" "$3" "${7:-}" "$4" >> "$1"
}
# verdict LOG CASE [ENERGY] [FILE] [GREP]: "ok" or "fail: reason"
verdict() { python3 "$M" check "$1" "$T/work" "${4:-}" "${5:-}" "${3:-}" "$T/facts.json" "$2" | paste -sd' ' - | sed 's/ $//; s/ /: /'; }

mkdir -p "$T/work/run_configs"; echo '{"seed": 1}' > "$T/work/run_configs/a.json"
run_log "$T/good.log" -1.116759 -1.85238818 -1.13728383
run_log "$T/repeat.log" -1.116759 -1.85238818 -1.13728383
run_log "$T/other.log" -1.116759 -1.85238817 -1.13728382
run_log "$T/hf.log" -1.117000 -1.85238818 -1.13728383
run_log "$T/below.log" -1.116759 -1.86 -1.14489566
run_log "$T/steps.log" -1.116759 -1.85238818 -1.13728383 33 31
run_log "$T/evals.log" -1.116759 -1.85238818 -1.13728383 41 30
run_log "$T/two.log" -1.116759 -1.85 -1.1348
run_log "$T/one.log" -1.116759 -1.85 -1.1348
run_log "$T/two.log" -7.861865 -1.077 -7.8810 9 8 ' + frozen core' '-7.882097 Ha'
: > "$T/quiet.log"

check "a good run passes" "$(verdict "$T/good.log" exact)" "ok"
check "another Hartree-Fock energy fails" "$(verdict "$T/hf.log" exact)" "fail: Hartree-Fock energy -1.117000, PySCF alone gives -1.116759"
check "an energy below the exact one fails" "$(verdict "$T/below.log" exact)" "fail: total energy -1.14489566 lies below the exact energy -1.13728380"
run_log "$T/excited.log" -1.116759 -1.85238818 -1.13728383 33 30 '' '-1.106284 Ha'
check "another exact energy fails" "$(verdict "$T/excited.log" exact)" "fail: exact energy -1.106284, PySCF alone gives -1.137284"
run_log "$T/unknown.log" -1.116759 -1.85238818 -1.13728383 33 30 '' 'not available, the problem is too large or did not converge.'
check "a run without its exact energy fails" "$(verdict "$T/unknown.log" exact)" "fail: exact energy not available, PySCF alone gives -1.137284"
check "too large for an exact energy passes" "$(verdict "$T/unknown.log" large)" "ok"
grep -v 'Exact energy' "$T/good.log" > "$T/silent.log"
check "a run that does not log its exact energy fails" "$(verdict "$T/silent.log" exact)" "fail: 0 exact energies in the log for 1 molecules"
cp "$T/below.log" "$T/admitted.log"; echo 'x - WARNING - Outcome: invalid, the final state lies below the exact energy' >> "$T/admitted.log"
check "an energy below the exact one passes when the run says so" "$(verdict "$T/admitted.log" exact)" "ok"
run_log "$T/both.log" -1.116759 -1.86 -1.14489566
echo 'x - WARNING - Outcome: invalid, the final state lies below the exact energy' >> "$T/both.log"
run_log "$T/both.log" -7.861865 -1.08 -7.8900 9 8 ' + frozen core' '-7.882097 Ha'
check "one admission does not excuse a second molecule" "$(verdict "$T/both.log" two)" "fail: total energy -1.14489566 lies below the exact energy -1.13728380"
run_log "$T/slightly.log" -1.116759 -1.852391 -1.13728680
check "3 microhartree below the exact energy fail" "$(verdict "$T/slightly.log" exact)" "fail: total energy -1.13728680 lies below the exact energy -1.13728380"
check "a sampled run has a margin" "$(verdict "$T/below.log" sampled)" "ok"
run_log "$T/far.log" -1.116759 -2.07 -1.34800000
check "a sampled run beyond its margin fails" "$(verdict "$T/far.log" sampled)" "fail: total energy -1.34800000 lies below the exact energy -1.13728380"
check "too many steps fail" "$(verdict "$T/steps.log" exact)" "fail: 31 steps, the limit was 30"
check "too many evaluations fail" "$(verdict "$T/evals.log" exact)" "fail: 41 evaluations, the limit was 40"
check "every molecule is checked, frozen core included" "$(verdict "$T/two.log" two)" "ok"
check "a missing molecule fails" "$(verdict "$T/one.log" two)" "fail: 1 results in the log for 2 molecules"
check "a quiet log has nothing to check" "$(verdict "$T/quiet.log" exact)" "ok"
check "a case without facts is not checked" "$(verdict "$T/below.log" unknown)" "ok"

check "energy: inside" "$(verdict "$T/good.log" exact 'total:-1.1372838+-0.000002')" "ok"
check "energy: outside" "$(verdict "$T/good.log" exact 'total:-1.1372+-0.00001')" "fail: energy -1.13728383 is not within 1e-05 of -1.13720000"
check "energy: frozen core line" "$(verdict "$T/two.log" two 'total:-7.881+-0.0001')" "ok"
check "energy: malformed" "$(verdict "$T/good.log" exact 'abc' | cut -c1-29)" "fail: expect_energy 'abc' is "
check "max:hf: below Hartree-Fock" "$(verdict "$T/good.log" exact max:hf+0.001)" "ok"
run_log "$T/high.log" -1.116759 -1.8298 -1.1147
check "max:hf: too far above" "$(verdict "$T/high.log" exact max:hf+0.001)" "fail: total energy -1.11470000 is 0.002059 Ha above Hartree-Fock"
check "max:hf: no energies in the log" "$(verdict "$T/quiet.log" exact max:hf+0.001)" "fail: no Hartree-Fock or total energy in the log"
check "same: equal to the last digit" "$(verdict "$T/repeat.log" exact same:good)" "ok"
check "same: one digit off fails" "$(verdict "$T/other.log" exact same:good | cut -c1-17)" "fail: best energy"
check "same: the other did not run" "$(verdict "$T/good.log" exact same:nothing | cut -d: -f1)" "env"
check "file: found" "$(verdict "$T/good.log" exact '' 'run_configs/*.json' '"seed": 1')" "ok"
check "file: lacks the text" "$(verdict "$T/good.log" exact '' 'run_configs/*.json' '"seed": 2' | cut -d: -f1)" "fail"

check "missing: none" "$(python3 "$M" missing "$T/facts.json"; echo $?)" "$(printf '\n0')"
echo '{"missing": ["--new-flag", "--basis x"], "cases": {}}' > "$T/gap.json"
check "missing: named, rc 1" "$(python3 "$M" missing "$T/gap.json"; echo $?)" "$(printf -- '--new-flag, --basis x\n1')"

# compare: two result folders
mkdir "$T/old" "$T/new"
for d in old new; do
  printf 'id\tgroup\tmolecule\targs\nc1\tg\tH2\t--seed 1\nc2\tg\tH2\t--x\nc3\tg\tH2\t--seed 1\n' > "$T/c.tsv"
  printf 'step\tresult\tsecs\ngate\tok\t300\n' > "$T/$d/steps.tsv"
done
row() { printf '%s\tg\t0\t%s\t%s\tBest energy: %s Ha\n' "$@"; }
{ echo $'id\tgroup\texit\tsecs\tverdict\tdecisive'; row c1 10 pass -1.85; row c2 10 pass -1.85; row c3 10 pass -1.85; } > "$T/old/matrix.tsv"
{ echo $'id\tgroup\texit\tsecs\tverdict\tdecisive'; row c1 90 pass -1.84; row c2 12 pass -1.70; row c3 10 fail -1.85; } > "$T/new/matrix.tsv"
check "compare: verdict, seeded energy and time; not an unseeded energy" "$(python3 "$M" compare "$T/old" "$T/new" "$T/c.tsv" | sed 's/^  //' | paste -sd'|' -)" \
  "compared with old: 3 changes|matrix.tsv c1: 10 s -> 90 s|matrix.tsv c1: best energy -1.85 -> -1.84|matrix.tsv c3: pass -> fail"
check "compare: nothing changed" "$(python3 "$M" compare "$T/old" "$T/old" "$T/c.tsv" | head -n 1)" "compared with old: no changes"

check "case file: ids are unique" "$(cut -f1 "$CASES" | sort | uniq -d)" ""
check "case file: same: and needs name a case that comes first" "$(awk -F'\t' '
  { for (i = 11; i <= 12; i++) { want = $i; if (i == 12 && sub(/^same:/, "", want) == 0) want = ""; if (want != "" && !(want in seen)) print $1 } seen[$1] = 1 }' "$CASES")" ""
finish
