"""The numbers behind `gpu-qp matrix`: what every case should give, and whether it did.

matrix.py probe CASES STACK_MOLECULES CHECKOUT_DATA > facts.json
    Runs inside the GPU image. For every case that should succeed: the exact and the Hartree-Fock
    energy of its molecules, computed with PySCF alone, and the limits it was given. Also the
    options, option values and pairs of ansatz and basis set that no case uses.
matrix.py missing FACTS
    Runs on the host. Prints those options; exit 1 when there are any.
matrix.py compare OLD NEW CASES
    Runs on the host after `gpu-qp verify`. OLD and NEW are the result folders of two runs. Prints what
    changed: verdicts, energies of cases with a fixed seed, cases and steps that take much longer, test
    counts per Python version. Never fails: it is there to be read.
matrix.py check LOG WORK FILE GREP ENERGY FACTS ID
    Runs on the host after a case with the right exit code and text. Prints two lines: ok, fail or
    env, and the reason.
"""

import csv
import glob
import json
import os
import re
import shutil
import subprocess
import sys
from itertools import pairwise, product
from math import comb, sqrt
from pathlib import Path

NUMBER = r"[-+]?[0-9]*[.]?[0-9]+(?:[eE][-+]?[0-9]+)?"
HF_LINE = rf"HF reference energy: ({NUMBER}) Ha"
BEST_LINE = rf"Best energy: ({NUMBER}) Ha"
EXACT_LINE = rf"Exact energy: (?:({NUMBER}) Ha|not available)"
TOTAL_LINE = rf"Total energy \(electronic \+ nuclear repulsion(?: \+ frozen core)?\): ({NUMBER}) Ha"

# Above this size of the exact problem PySCF needs minutes; such a case has no exact energy.
MAX_DETERMINANTS = 1_000_000
# The log rounds the Hartree-Fock and the exact energy to 6 digits and the total energy to 8.
REFERENCE_TOLERANCE = 2e-6
EXACT_TOLERANCE = 1e-6


def read(path):
    return Path(path).read_text(encoding="utf-8", errors="replace")


# --- inside the image -------------------------------------------------------


def reference(molecule, basis, frozen, scale):
    """(Hartree-Fock, exact) total energy in Ha of one molecule from a molecule file."""
    from pyscf import ao2mo, fci, gto, mcscf, scf

    mol = gto.M(
        # scaling about any point gives the same distances
        atom=[[s, [scale * x for x in xyz]] for s, xyz in zip(molecule["symbols"], molecule["coords"])],
        unit=molecule.get("units", "angstrom"),
        basis=basis,
        charge=molecule.get("charge", 0),
        spin=molecule.get("multiplicity", 1) - 1,
        verbose=0,
        parse_arg=False,
    )
    mean_field = scf.RHF(mol).run()

    # one core orbital from lithium on, five from sodium on
    numbers = [gto.charge(s) for s in molecule["symbols"]]
    core = sum((z > 2) + 4 * (z > 10) for z in numbers) if frozen else 0
    orbitals = mean_field.mo_coeff.shape[1] - core
    electrons = mol.nelectron - 2 * core
    # the lowest state with this many electrons, whatever its spin
    up, down = electrons - electrons // 2, electrons // 2

    if comb(orbitals, up) * comb(orbitals, down) > MAX_DETERMINANTS:
        return float(mean_field.e_tot), None

    active = mcscf.CASCI(mean_field, orbitals, (up, down))
    one_body, constant = active.get_h1eff()
    two_body = ao2mo.restore(1, active.get_h2eff(), orbitals)
    # one state is not enough: with degenerate states the solver can miss the lowest one
    energies, _ = fci.direct_spin1.kernel(
        one_body, two_body, orbitals, (up, down), conv_tol=1e-11, max_cycle=300,
        nroots=min(4, comb(orbitals, up) * comb(orbitals, down)),
    )  # fmt: skip
    return float(mean_field.e_tot), float(min(energies.ravel()) + constant)


def read_cases(path):
    """The rows of the case file; the header need not name the optional columns."""
    optional = ["expect_file", "expect_file_grep", "needs", "expect_energy"]
    with open(path, encoding="utf-8", newline="") as handle:
        table = [line for line in csv.reader(handle, delimiter="\t", quoting=csv.QUOTE_NONE) if line]
    header = table[0] + [name for name in optional if name not in table[0]]
    return [dict(zip(header, line + [""] * (len(header) - len(line)))) for line in table[1:]]


def unused_options(parser, cases):
    """Options, and values of options with a fixed set, that no case passes."""
    words = [case["args"].replace("=", " ").split() for case in cases]
    used = {word for line in words for word in line}
    pairs = {pair for line in words for pair in pairwise(line)}

    missing = []
    for action in parser._actions:
        names = action.option_strings
        # --x and --no-x are two options of one action
        both = [[name] for name in names if name.startswith("--no-")] if action.nargs == 0 else []
        negated = {name for group in both for name in group}
        for group in [[name for name in names if name not in negated], *both]:
            if group and not used.intersection(group):
                missing.append(group[-1])
            elif action.choices and action.nargs != 0:
                missing += [
                    f"{group[-1]} {value}"
                    for value in action.choices
                    if not any((name, str(value)) in pairs for name in group)
                ]
    return missing


def probe(cases_path, stack_path, checkout_data):
    from quantum_pipeline.configs.parsing.argparser import QuantumPipelineArgParser

    parser = QuantumPipelineArgParser().parser
    cases = read_cases(cases_path)
    stack = json.loads(read(stack_path))
    molecules = {"H2": stack[:1], "LiH": stack[1:2], "ALL": stack}
    # as in qpcase.sh
    for name, file, index in (
        ("BeH2", "molecules.thesis.json", 3),
        ("NH3", "molecules.thesis.json", 5),
        ("H3+", "molecules.grid.json", 1),
        ("OH-", "molecules.grid.json", 5),
        ("BeH", "molecules.json", 4),
    ):
        molecules[name] = [json.loads(read(os.path.join(checkout_data, file)))[index]]

    facts, known, circuits = {}, {}, set()
    for case in cases:
        # a loaded configuration replaces what the arguments say
        if case["expect_exit"] != "0" or "--load" in case["args"] or case["molecule"] not in molecules:
            continue
        args = parser.parse_args(["--file", "x", *case["args"].split()])
        circuits.add((args.ansatz_type, args.basis))
        chosen = molecules[case["molecule"]]
        if args.molecule_index is not None:
            chosen = stack[args.molecule_index : args.molecule_index + 1]

        energies = []
        for molecule in chosen:
            key = json.dumps([molecule, args.basis, args.freeze_core, args.geometry_scale])
            if key not in known:
                known[key] = reference(molecule, args.basis, args.freeze_core, args.geometry_scale)
            energies.append(known[key])
        facts[case["id"]] = {
            "energies": energies,
            "shots": None if args.exact else args.shots,
            "noise": args.noise is not None,
            "max_steps": args.max_steps or args.max_iterations,
            "max_evaluations": args.max_evaluations,
        }

    choices = {action.dest: action.choices for action in parser._actions}
    missing = unused_options(parser, cases) + [
        f"--ansatz {ansatz} --basis {basis}"
        for ansatz, basis in product(choices["ansatz_type"], choices["basis"])
        if (ansatz, basis) not in circuits
    ]
    json.dump({"missing": missing, "cases": facts}, sys.stdout)


# --- on the host ------------------------------------------------------------


def missing(facts_path):
    names = json.loads(read(facts_path))["missing"]
    print(", ".join(names))
    return 1 if names else 0


def check_file(work, pattern, needle):
    files = [f for f in sorted(glob.glob(os.path.join(work, pattern.removeprefix("gen/")))) if os.path.isfile(f)]
    if not files:
        return "fail", f"no file matches {pattern}"
    if not needle:
        return "ok", ""

    absent = needle.startswith("!")
    want = needle[1:] if absent else needle
    texts = []
    for path in files:
        if path.lower().endswith(".pdf"):
            tool = shutil.which("pdftotext")
            if not tool:
                return "env", "pdftotext is not installed on this host (apt install poppler-utils), so the PDF text was not checked"
            texts.append(subprocess.run([tool, path, "-"], capture_output=True, text=True, check=False).stdout)
        else:
            texts.append(read(path))

    found = any(want in text for text in texts)
    if absent and found:
        return "fail", f"{pattern} contains {want!r}"
    if not absent and not found:
        return "fail", f"{pattern} lacks {want!r}"
    return "ok", ""


def check_energy(text, expected, log):
    if expected.startswith("same:"):
        # runs with one seed have to agree to the last digit of the log
        other = os.path.join(os.path.dirname(log), expected.removeprefix("same:") + ".log")
        if not os.path.exists(other):
            return "env", f"case {expected.removeprefix('same:')} did not run, so there is nothing to compare with"
        mine, theirs = re.findall(BEST_LINE, text), re.findall(BEST_LINE, read(other))
        if not mine or mine != theirs:
            return "fail", f"best energy {mine}, the other run has {theirs}"
        return "ok", ""

    if above := re.fullmatch(rf"max:hf\+({NUMBER})", expected):
        # check_physics compares the Hartree-Fock energy itself, and keeps the total above the exact one
        hartree_fock, totals = re.findall(HF_LINE, text), re.findall(TOTAL_LINE, text)
        if not hartree_fock or not totals:
            return "fail", "no Hartree-Fock or total energy in the log"
        gap = float(totals[-1]) - float(hartree_fock[-1])
        if gap > float(above[1]):
            return "fail", f"total energy {float(totals[-1]):.8f} is {gap:.6f} Ha above Hartree-Fock"
        return "ok", ""

    spec = re.fullmatch(rf"(total:)?\s*({NUMBER})\s*(?:\+-|\+/-|±)\s*({NUMBER})", expected)
    if not spec:
        return "fail", f"expect_energy {expected!r} is not VALUE+-TOL, total:VALUE+-TOL, max:hf+TOL or same:CASE"

    found = re.findall(TOTAL_LINE if spec.group(1) else BEST_LINE, text)
    if not found:
        return "fail", f"no '{'Total' if spec.group(1) else 'Best'} energy: X Ha' line in the log"
    value, want, tolerance = float(found[-1]), float(spec.group(2)), float(spec.group(3))
    if abs(value - want) > tolerance:
        return "fail", f"energy {value:.8f} is not within {tolerance:g} of {want:.8f}"
    return "ok", ""


def check_physics(text, fact):
    """Checks that hold for every run: no expectation in the case file is needed."""
    hartree_fock = [float(x) for x in re.findall(HF_LINE, text)]
    totals = [float(x) for x in re.findall(TOTAL_LINE, text)]
    logged_exact = re.findall(EXACT_LINE, text)
    if not hartree_fock and not totals:
        return "ok", ""  # --log-level WARNING or ERROR prints no energies

    expected = fact["energies"]
    if len(hartree_fock) != len(expected) or len(totals) != len(expected):
        return "fail", f"{len(totals)} results in the log for {len(expected)} molecules"

    if len(logged_exact) != len(expected):
        return "fail", f"{len(logged_exact)} exact energies in the log for {len(expected)} molecules"

    # a sampled energy scatters around the true one, by about 2 Ha / sqrt(shots) for these molecules
    slack = 8 / sqrt(fact["shots"]) if fact["shots"] else EXACT_TOLERANCE
    below = []

    for (want_hf, exact), hf, logged, total in zip(expected, hartree_fock, logged_exact, totals):
        if abs(hf - want_hf) > REFERENCE_TOLERANCE:
            return "fail", f"Hartree-Fock energy {hf:.6f}, PySCF alone gives {want_hf:.6f}"

        if exact is None:
            continue

        if not logged or abs(float(logged) - exact) > REFERENCE_TOLERANCE:
            return "fail", f"exact energy {logged or 'not available'}, PySCF alone gives {exact:.6f}"

        if total < exact - slack:
            below.append(f"total energy {total:.8f} lies below the exact energy {exact:.8f}")

    # a run may end there when it says so itself
    if len(below) > text.count("Outcome: invalid"):
        return "fail", below[0]

    for evaluations, steps in re.findall(r"completed (\d+) evaluations(?: over (\d+) steps)?", text):
        if fact["max_steps"] and steps and int(steps) > fact["max_steps"]:
            return "fail", f"{steps} steps, the limit was {fact['max_steps']}"
        if fact["max_evaluations"] and int(evaluations) > fact["max_evaluations"]:
            return "fail", f"{evaluations} evaluations, the limit was {fact['max_evaluations']}"
    return "ok", ""


def check(log, work, pattern, needle, energy, facts_path, case):
    text = read(log)
    fact = json.loads(read(facts_path))["cases"].get(case)

    results = [
        check_file(work, pattern, needle) if pattern else ("ok", ""),
        check_energy(text, energy, log) if energy else ("ok", ""),
        check_physics(text, fact) if fact else ("ok", ""),
    ]
    status, why = next((r for r in results if r[0] != "ok"), ("ok", ""))
    print(status)
    print(why)
    return 0


def rows(path):
    """A tab separated file as {first column: row}; empty when the run did not write it."""
    if not os.path.exists(path):
        return {}
    lines = [line.split("\t") for line in read(path).splitlines()]
    return {line[0]: dict(zip(lines[0], line, strict=False)) for line in lines[1:]}


def much_longer(old, new):
    """Twice the time and more than half a minute on top: less than that is noise on this host."""
    return float(new) > 2 * float(old) and float(new) - float(old) > 30


def compare(old_dir, new_dir, cases_path):
    seeded = {case["id"] for case in read_cases(cases_path) if "--seed" in case["args"]}
    changes = []

    for name in ("matrix.tsv", "matrix-cpu.tsv"):
        old, new = rows(os.path.join(old_dir, name)), rows(os.path.join(new_dir, name))
        for case in old.keys() & new.keys():
            before, after = old[case], new[case]
            if before["verdict"] != after["verdict"]:
                changes.append(f"{name} {case}: {before['verdict']} -> {after['verdict']}")
                continue
            if much_longer(before["secs"], after["secs"]):
                changes.append(f"{name} {case}: {before['secs']} s -> {after['secs']} s")
            energies = [re.findall(BEST_LINE, row["decisive"]) for row in (before, after)]
            if case in seeded and all(energies) and abs(float(energies[0][0]) - float(energies[1][0])) > 1e-6:
                changes.append(f"{name} {case}: best energy {energies[0][0]} -> {energies[1][0]}")
        if old and new:
            gone = sorted(old.keys() - new.keys())
            changes += [f"{name}: no longer run: {', '.join(gone)}"] if gone else []

    for name, columns in (("pythons.tsv", ("result", "passed", "versions")), ("steps.tsv", ("result",))):
        old, new = rows(os.path.join(old_dir, name)), rows(os.path.join(new_dir, name))
        for key in old.keys() & new.keys():
            changes += [
                f"{key}: {column} {old[key][column]} -> {new[key][column]}"
                for column in columns
                if old[key][column] != new[key][column]
            ]
            if much_longer(old[key]["secs"], new[key]["secs"]):
                changes.append(f"{key}: {old[key]['secs']} s -> {new[key]['secs']} s")

    print(f"compared with {os.path.basename(old_dir.rstrip('/'))}: {len(changes) or 'no'} changes")
    print("\n".join(f"  {change}" for change in sorted(changes)))
    return 0


if __name__ == "__main__":
    commands = {"probe": probe, "missing": missing, "check": check, "compare": compare}
    if len(sys.argv) < 2 or sys.argv[1] not in commands:
        sys.exit(__doc__)
    sys.exit(commands[sys.argv[1]](*sys.argv[2:]))
