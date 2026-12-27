"""The numbers behind `gpu-qp matrix`: what every case should give, and whether it did.

matrix.py probe CASES STACK_MOLECULES THESIS_MOLECULES > facts.json
    Runs inside the GPU image. For every case that should succeed: the exact and the Hartree-Fock
    energy of its molecules, computed with PySCF alone, and the limits it was given. Also the
    options and option values of the CLI that no case uses.
matrix.py missing FACTS
    Runs on the host. Prints those options; exit 1 when there are any.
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
from itertools import pairwise
from math import comb, sqrt
from pathlib import Path

NUMBER = r"[-+]?[0-9]*[.]?[0-9]+(?:[eE][-+]?[0-9]+)?"
HF_LINE = rf"HF reference energy: ({NUMBER}) Ha"
BEST_LINE = rf"Best energy: ({NUMBER}) Ha"
TOTAL_LINE = rf"Total energy \(electronic \+ nuclear repulsion(?: \+ frozen core)?\): ({NUMBER}) Ha"

# Above this size of the exact problem PySCF needs minutes; such a case has no exact energy.
MAX_DETERMINANTS = 1_000_000
# The log rounds the Hartree-Fock energy to 6 digits and the total energy to 8.
HF_TOLERANCE = 2e-6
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
    energy, _ = fci.direct_spin1.kernel(one_body, two_body, orbitals, (up, down), conv_tol=1e-11)
    return float(mean_field.e_tot), float(energy + constant)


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


def probe(cases_path, stack_path, thesis_path):
    from quantum_pipeline.configs.parsing.argparser import QuantumPipelineArgParser

    parser = QuantumPipelineArgParser().parser
    cases = read_cases(cases_path)
    stack = json.loads(read(stack_path))
    thesis = json.loads(read(thesis_path))
    molecules = {"H2": stack[:1], "LiH": stack[1:2], "BeH2": thesis[3:4], "NH3": thesis[5:6], "ALL": stack}

    facts, known = {}, {}
    for case in cases:
        # a loaded configuration replaces what the arguments say
        if case["expect_exit"] != "0" or "--load" in case["args"] or case["molecule"] not in molecules:
            continue
        args = parser.parse_args(["--file", "x", *case["args"].split()])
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

    json.dump({"missing": unused_options(parser, cases), "cases": facts}, sys.stdout)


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

    spec = re.fullmatch(rf"(total:)?\s*({NUMBER})\s*(?:\+-|\+/-|±)\s*({NUMBER})", expected)
    if not spec:
        return "fail", f"expect_energy {expected!r} is not VALUE+-TOL, total:VALUE+-TOL or same:CASE"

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
    if not hartree_fock and not totals:
        return "ok", ""  # --log-level WARNING or ERROR prints no energies

    expected = fact["energies"]
    if len(hartree_fock) != len(expected) or len(totals) != len(expected):
        return "fail", f"{len(totals)} results in the log for {len(expected)} molecules"

    # a sampled energy scatters around the true one, by about 2 Ha / sqrt(shots) for these molecules
    slack = 8 / sqrt(fact["shots"]) if fact["shots"] else EXACT_TOLERANCE
    for (want_hf, exact), hf, total in zip(expected, hartree_fock, totals):
        if abs(hf - want_hf) > HF_TOLERANCE:
            return "fail", f"Hartree-Fock energy {hf:.6f}, PySCF alone gives {want_hf:.6f}"
        if exact is not None and total < exact - slack:
            return "fail", f"total energy {total:.8f} lies below the exact energy {exact:.8f}"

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


if __name__ == "__main__":
    commands = {"probe": probe, "missing": missing, "check": check}
    if len(sys.argv) < 2 or sys.argv[1] not in commands:
        sys.exit(__doc__)
    sys.exit(commands[sys.argv[1]](*sys.argv[2:]))
