# gpu-qp Role

## Driving gpu-qp

Read this first; do not learn the tool from `templates/gpu-qp.sh.j2`. `ssh gpu 'gpu-qp help'` prints the short index,
`gpu-qp help COMMAND` (or `COMMAND -h`) one command in full: what it changes, what it refuses, its exit codes, the
next step.

```bash
ssh gpu 'gpu-qp test tests/ml' < <(qp-tree)     # tests of the worktree you are in, uncommitted files included
ssh gpu 'gpu-qp gate' < <(qp-tree)              # ruff, format, mypy, tests, docs; about 10 min
ssh gpu 'gpu-qp verify' < <(qp-tree)            # everything: gate, tests, Python 3.10 to 3.14, both images, matrix; about 2 h
ssh gpu 'gpu-qp sync --build' < <(qp-tree)      # make the host checkout this tree and build the GPU image
ssh gpu 'gpu-qp py - SEED=4' < probe.py         # a script in the GPU image, with SEED in its environment
ssh gpu 'gpu-qp info'                           # is the host free, and what runs on it
```

- **`qp-tree`** (`scripts/gpu-qp/qp-tree`) writes the worktree you are in as a tar to stdout; it only reads. Put it on
  the path once: `ln -s ~/code/cloud/scripts/gpu-qp/qp-tree ~/.local/bin/`.
- **One command per call, and it starts with `ssh gpu '...'`.** The workstation shell hook lets nothing else through and
  rejects a second `ssh` word, heredocs included. Send files over stdin.
- **Do not poll.** Anything over 2 min (`gate`, a build, a matrix) is one background call: it ends with the job and
  prints the result. `--detach` makes a job survive a lost connection; `gpu-qp wait` then returns when it ends.
- **No pipes needed.** Commands print the answer: counts, failures, the path of the full log. `gpu-qp log test`, `log
  gate` and `log matrix` print the last result again, `-n LINES` the end of the full log.
- **Where things are** (`~/gpu-qp/`): `src/quantum-pipeline` the checkout (origin is the workstation repo), `work/`
  one folder per `test` or `gate` run (the five newest), `logs/`, `gen/` outputs of `run`, `matrix` and `py`, `bench/`
  campaign run trees and the lock, `data/` the rendered molecules. Helpers: `/usr/local/lib/gpu-qp`. The ML stack and
  the benchmark are `ml-*` containers; the GPU image is `quantum-pipeline:gpu`.
- **Safe at any time, change nothing:** `help`, `info`, `log`, `wait`, `status`, `runs`, `fetch`, `fingerprint`,
  `start --check`, `resume --dry-run`, `matrix --list`.
- **Refused while a campaign holds the lock** (they would disturb its timings or its code and image):
  `test gate sync pull build check run py matrix scan`. The message names the run, since when, how to look
  and how to override (`GPU_QP_IGNORE_RUN=1`; never for `pull sync build`).
- **Rewrites or destroys state:** `sync` and `pull --reset` discard uncommitted edits in the host checkout; `build`
  replaces the image `quantum-pipeline:gpu`; `start`, `stop`, `resume` and `close` act on campaign data, `stop --now`
  kills the cell in flight and `close` is final. `test` and `gate` touch neither the checkout nor another session's
  run.
- **Leftover containers.** Killing a docker client (a timeout, ^C, a lost connection) does not stop its container: it
  keeps running and slows everything else. Every container the tool starts has a name (`gpu-qp-case-*`, `-run-`,
  `-py-`, `-check-`, `-dev-`, `-scan-`) and is stopped by its own command when that ends abnormally. `gpu-qp info`
  shows any that still run, with their age; `gpu-qp reap` stops them and the detached jobs, another session's test
  included.
- **Exit codes:** 0 done; 1 it ran and failed, or the host state refuses it (lock held, no checkout, no image);
  2 wrong usage (the message names the closest valid command or option); 3 only from `wait --for`: still running.
  `run` and `py` return the program's own code.

## What the role installs

Prepares a GPU host (bare metal or cloud VM) to run the
[quantum-pipeline](https://github.com/straightchlorine/quantum-pipeline) VQE solver on NVIDIA GPUs. Software only:
Docker, NVIDIA driver (optional), container toolkit, a locally compiled GPU image and a compose stack. No provider
provisioning.

Deploy order: GPU present and `gpu_qp_cuda_arch` matches; driver + DKMS (skippable for provider images); Docker
then toolkit with the `nvidia` runtime; build (or pull) the image and render `molecules.json`; compose stack (an
on-demand worker plus `nvidia_gpu_exporter` on `:9835`); `gpu-qp check` plus a short real VQE as post-deploy.

- The exporter is not wired to monitoring: no firewall rule opens `:9835`, no Prometheus target (host_vars opens
  only node-exporter `:9100`).
- Retention: nothing backs up the host. `gpu-qp fetch` is the only way results leave it; fetch before teardown or a
  disk wipe.

## Inputs

Defaults in `defaults/main.yml`. Required in host_vars: `gpu_qp_cuda_arch` (`6.1` Pascal, `7.5` Turing, `8.6`
Ampere, `8.9` Ada).

| Variable | Purpose |
|---|---|
| `gpu_qp_image_mode` | `build` (default): compile qiskit-aer for `gpu_qp_cuda_arch` only from the checkout's `docker/Dockerfile.gpu`; `pull`: published `:gpu` tag (Pascal+ from 2.3.0; earlier tags are sm_86 only and fail with `no kernel image is available`) |
| `gpu_qp_image_ref`, `gpu_qp_image_force_rebuild` | source ref; bump the latter to rebuild regardless of the fingerprint |
| `gpu_qp_driver_install` | `false` for provider images that ship the driver |
| `gpu_qp_kernel_guard` | kernel pin, see below |
| `gpu_qp_smoke_test_*` | post-deploy GPU run |
| `gpu_qp_bench_min_free_gb` | disk floor for benchmark runs |
| `gpu_qp_dev_image`, `gpu_qp_dev_python_base`, `gpu_qp_dev_pdm_version`, `gpu_qp_test_jobs` | dev images of `gpu-qp test` and `gate`: tag prefix, Python base, pdm version, default workers and cores |
| `gpu_qp_teardown_keep_image`, `gpu_qp_teardown_discard_bench` | teardown opt-ins |

Aer version and the CUDA toolkit (digest-pinned `FROM`) come from `Dockerfile.gpu`, never from the role.

**No forward-compat `libcuda`.** NVIDIA CUDA base images ship one that `ldconfig` resolves ahead of the driver's.
On GeForce it fails (`CUDA_ERROR_COMPAT_NOT_SUPPORTED_ON_DEVICE`, reported by Aer as `No CUDA device available!`
while `nvidia-smi` works). `Dockerfile.gpu` therefore compiles on a CUDA image but runs on plain Ubuntu, and
`gpu-qp build` refuses a revision whose last `FROM` is `nvidia/cuda`.

## Host tool

`/usr/local/bin/gpu-qp` (helpers in `/usr/local/lib/gpu-qp`). `gpu-qp help` is the index, `gpu-qp help COMMAND` or
`COMMAND -h` the full text of one command; an unknown command or option exits 2 naming the closest valid one.

| Command | Does |
|---|---|
| `test [PYTEST-ARG]...` | pytest on the tree on stdin, in a folder and a container of its own: 4 at a time, then the tests marked `integration` one at a time, because they start containers and broke each other in parallel. Prints one line when all pass, otherwise the tracebacks (80 lines at most), the failed ids and the counts. `--checkout` tests the host checkout, `--image` uses the libraries of the built GPU image, `--jobs N`, `--rebuild-env`, `--detach` |
| `gate` | ruff check, ruff format --check, mypy on `quantum_pipeline/`, the default tests and `mkdocs build --strict` on the tree on stdin (or `--checkout`): one line per step, the end of the output under a failed one; exit 1 names the first failing step |
| `pythons [--newest] [VERSION]...` | builds the wheel of the tree on stdin, installs it in a clean container for every Python version in the package's classifiers and runs the tests against the installed package; with the versions of the lock files, or with `--newest` the ones a user gets from `pip install` today. One line per version with the counts and the main library versions; about 8 min |
| `verify [--detach]` | everything in one command, always the same steps in the same order: `gate`, `test`, `pythons`, `pythons --newest`, `sync --build`, `check`, `matrix --jobs 3`, `build --cpu`, `matrix --cpu`. Ends on a table with one line per step and on what changed since the previous run: verdicts, energies of cases with a seed, times, test counts, library versions. Exit 1 when a step failed. Like `sync --build` it replaces the checkout and the image; about 2 h. Results stay in `~/gpu-qp/verify/<UTC>/` (`steps.tsv`, `pythons.tsv`, `matrix.tsv`, `matrix-cpu.tsv`, the output of each step); `log verify` shows the last table |
| `sync [--build]` | make the host checkout equal the tree on stdin: base commit, then every file as sent, deletions included; the build revision becomes `<base>+patched-<tree hash>` |
| `pull [--reset] [BRANCH]` | fast-forward the host checkout (switching branch first); `--reset` hard-resets to origin, also after a `sync` |
| `build [--force] [--cpu] [--detach]` | build the image with `CUDA_ARCH`; skipped while the build fingerprint (args + source revision) matches; log in `logs/build-<UTC>.log` |
| `check` | proves the image runs on the GPU (Bell circuit with `device="GPU"`, no CPU fallback; `ldd` over Aer) |
| `run [--cpu] [OPTION]...` | one simulation, GPU by default; options override the role's defaults by name; output in `gen/<UTC>/` (`run.log`, `run.json`, report) |
| `py [--gpu] [--in last] [FILE\|-] [NAME=VALUE]... [-- ARG...]` | run a Python script (file on the host or stdin) in the built image with the checkout's package first on the path; `--in last` uses the tree and the libraries of the newest `test` or `gate` run; files written to the working directory stay in `gen/py-<UTC>-<pid>/` |
| `matrix [--group NAME]... [--only ID]... [--jobs N] [--cpu] [--list] [--force] [--detach]` | the validation matrix (`files/matrix-cases.tsv`; `--list` prints every case and the count), 600 s per case; verdicts pass / fail / env (host limit) / info; prints the counts and the cases that did not pass; writes `gen/matrix-<UTC>/summary.tsv` and one log and work dir per case; exits 1 on any fail; `--cpu` runs the cases without `--gpu` in the CPU image of `build --cpu` (`quantum-pipeline:cpu-verify`, not the one of the benchmark) and without a GPU; `--jobs N` runs N shares of the groups side by side and joins the results; all groups take about 2 h, with `--jobs 3` about one; refuses to start while leftover containers run (`--force`); `GPU_QP_CASE_TIMEOUT=SECONDS` replaces the 600 s case limit (to test the timeout path); see "Matrix case file" below |
| `scan [--all] [IMAGE]` | Trivy scan (`gpu_qp_trivy_image`) filtered as CI uploads (HIGH/CRITICAL with a fix, minus `.trivyignore`); JSON in `logs/scan-<UTC>.json` |
| `info` | one screen: load, memory, disk, GPUs and their use, checkout, image and whether it matches the checkout, campaign, this tool's containers, other containers and busy processes, the newest build, matrix, test and gate; allowed during a campaign |
| `log [build\|test\|gate\|env\|run] [-n LINES]`, `log matrix [CASE]` | the newest result of that kind with its age and whether it is still running: for `test` and `gate` the report, for `matrix` the counts and the cases that did not pass |
| `wait [build\|matrix\|test\|gate] [--for SECONDS]` | returns when the last `--detach` job ends, with its result; exit 0 finished ok, 1 failed or died, 2 none on record, 3 still running after `--for`; records in `~/gpu-qp/jobs/<kind>.{out,pid,start,rc}` |
| `reap` | stop the detached jobs and every container this tool started (by name; never campaign `ml-*` containers or the exporter); the safety net for a killed client |

The deploy clones the source once; afterwards `gpu-qp pull` owns the checkout, so a re-deploy never resets a pulled
branch.

### Matrix case file (`files/matrix-cases.tsv`)

One row per case, tab separated, installed as `~/gpu-qp/matrix-cases.tsv`. The case count is the file's, never a
number in a document: `gpu-qp matrix --list` ends on it and `gpu-qp help matrix` prints it. Columns: `id group
molecule args expect_exit expect_substr est_s note`, then four optional ones (a row may stop after any column, so
eight-column rows stay valid, and the header need not name them): `expect_file`, `expect_file_grep`, `needs`,
`expect_energy`.

- **Run:** `molecule` is H2, LiH (the stack's `molecules.json`), BeH2, NH3, H3+, OH-, BeH (from the
  checkout's `data/`, seen at `/checkout/` in the container, only for those cases), ALL or NONE. Each
  case is one container run with a 600 s limit in `gen/matrix-<UTC>/<id>/` (its `gen/` and `run_configs/`) and
  the combined output in `<id>.log`.
- **Verdict:** `pass` when every expectation set holds, `fail` otherwise, `env` for a host limit (`IBM Quantum
  connection failed`, `Invalid combination of simulation method and device`, `KafkaProducerError`, no
  `pdftotext`, a needed case that did not pass), `info` when the row has no expectation. `expect_substr` with a
  leading `!` must be absent. If the host cannot create the container at all the matrix stops after the first
  case instead of failing all of them alike.
- **`expect_file`:** a glob relative to the case's work dir (`gen/x` is `x` there, `run_configs/x` stays); fails
  when nothing matches. `expect_file_grep`: a fixed string that must occur in a matched file, `!` in front for
  absent; a PDF is read with `pdftotext` (package `poppler-utils`, installed by the role's packages task; a host
  without it reports `env`).
- **`needs`:** the id of an earlier case, run first (also under `--only`); its `run_configs/*.json` is copied
  into this case and `@CFG@` in `args` becomes that file's path in the container, so a `--dump` then a `--load`
  is two rows. A needed case that did not pass gives this one `env`.
- **`expect_energy`:** `VALUE+-TOL` against the last `Best energy: X Ha` line of the log, which is the
  electronic energy (about -1.852 Ha for H2 at STO-3G; the total with nuclear repulsion is -1.137284 Ha), or
  `total:VALUE+-TOL` against the last `Total energy (...): X Ha` line; fails when outside the tolerance or absent.
  `max:hf+TOL` wants a total energy of at most the run's Hartree-Fock energy plus TOL.
  `same:CASE` wants the best energy of that case to the last digit, for repeated seeds and a `--dump` with its
  `--load`; `env` when that case did not run.
- **Checked without a column** (`files/matrix.py`), on every case that should succeed: the Hartree-Fock and the
  exact energy equal the ones PySCF gives without the solver, no total energy lies below the exact one unless the
  run itself logs `Outcome: invalid` (sampled runs get a margin of 8 Ha / sqrt(shots)), the step and evaluation
  limits held. The matrix computes the exact energies in the image first, into `facts.json`.
- **Every option has a case.** The same step compares the case file with the solver's own parser. A full matrix gets a
  row `every-option`, which fails when an option, a value of one with a fixed set, or a pair of ansatz and basis
  set is in no case; a run of chosen
  groups only prints a note. So a new solver option needs a row here.
- **Group `cross`:** every ansatz with every basis set on H2, on CPU and GPU, and on H3+; ExcitationPreserving on OH-
  and BeH (one unpaired electron), with and without `--freeze-core`. One optimiser step from Hartree-Fock, so the energy
  must lie between the exact one and Hartree-Fock + 1 mHa. At cc-pVDZ (20 qubits) one evaluation, from a random
  start or, for ExcitationPreserving, from Hartree-Fock plus a push of 0.5:
  only the Hartree-Fock energy and the lower bound are checked.
- **Group `exact`:** runs that must reach the exact energy: every optimiser on the analytic path, on Aer and on the
  GPU, every simulation method and transpiler level, a stretched and a frozen-core molecule.
- **Not covered:** Kafka delivery against a real broker (the `kafka` cases check argument handling and the
  failure path against a closed port), anything beyond a file's existence and fixed text (no PDF layout or plot
  checks), IBM hardware (no credentials on the host).

### Dev environment (`test`, `gate`)

The project's tests, mypy and docs need pytest, ruff, mkdocs and Java, which the runtime images lack. The first run
with a new `pdm.lock` builds a dev image `quantum-pipeline:dev-<key>` from it (python base `gpu_qp_dev_python_base`,
pdm `gpu_qp_dev_pdm_version`, hashes checked; CPU Aer from PyPI as on the workstation): 5 to 15 min and about 3 GiB.
The key is the hash of `pdm.lock`, the base, the pdm version and the recipe in `templates/gpu-qp.sh.j2`; the two
newest images stay, so worktrees with different locks do not rebuild on every switch. `test --rebuild-env` forces a
rebuild. The dev group also sits in `/opt/testtools` of that image, which `test --image` copies out once and adds to
the GPU image's path.

Each run unpacks its tree into `~/gpu-qp/work/run-<UTC>-<pid>/`; the five newest folders stay for a look and for `py
--in last`, the folder of a live run is never removed. A sent tree has no `.git`; `gate` adds the host checkout's, set
to the base commit, because the docs step reads page dates from the history. Containers run as the calling user with
`--userns=host` (the daemon remaps user namespaces) and `--cpus gpu_qp_test_jobs` (4 of the 6 cores). Only the
one-at-a-time part gets the Docker socket and the host's network, so that testcontainers can start brokers and reach
them on `localhost`; that is full control of the host's Docker, which the calling user has anyway. `gpu-qp
fingerprint` ignores the dev images.

Two workarounds for the container, both found on the host: the calling user has no passwd entry in the image, so so the
host's `/etc/passwd` is mounted (else Spark tests fail with "Invalid UID"; since Spark 4.3 `HADOOP_USER_NAME` is not
enough); and the dev image
puts a small `git` wrapper first on the path that turns the exclude-only `--diff-filter=r` of the docs revision-date
plugin into an explicit filter (Debian's git 2.47 selects nothing for it, so `mkdocs build --strict` warned "has no git
logs" for every page). An extra `-q` hides
pytest's summary line and with it the counts, because the project's own options already say `-q`.

## Benchmark runs

The thesis benchmark (phases of molecule x seed cells over CPU and GPU lanes, one container per cell). One run at a
time holds the host. A run keeps the code, lane matrix and compose override it started with, so a deploy never
changes it. Run trees under `~/gpu-qp/bench` hold data only.

| Command | Does |
|---|---|
| `status [--run NAME] [SECTION]... [PHASE]...` | host, GPU, per-phase progress, newest errors, remaining-time estimate; `--pipe/--airflow/--iceberg/--monitor/--batch` probe the stack (off by default), `--all` shows everything |
| `start (--run NAME \| --check) [--upgrade-lib] [--allow-host-change] [--phases "P1 P2"] [PHASE]...` | start or resume a run in the background (done cells skipped); phases required the first time; refuses a done, closed or legacy run, a second run, or a failed preflight; first restarts stopped stack containers; `--check` prints one ok/FAIL line per preflight check and changes nothing |
| `resume [--run NAME [--phases ...]] [--allow-host-change] [--dry-run]` | restart what a power-off or stop left unfinished |
| `stop [--run NAME] [--now]` | graceful: the cell in flight finishes (hours), run ends `STOPPED`; `--now` kills the process group and `docker stop`s cells (rerun on resume) |
| `stop (--by TIME \| --cancel)` | host-wide power-off cap: graceful stop now, hard stop at TIME (anything `date -d` reads); `--cancel` undoes it |
| `close --run NAME` | mark an abandoned run `CLOSED`; `resume`, `start` and the kernel pin skip it |
| `runs [NAME]` | tab-separated `NAME STATE DONE EXPECTED CURRENT NOTE`, one run with `NAME`; poll with `gpu-qp runs final \| tail -n 1 \| cut -f2` |
| `fetch --run NAME [--full]` | run as tar.gz on stdout (cell dirs only with `--full`): `ssh gpu 'gpu-qp fetch --run final' \| tar xzf -` |
| `fingerprint` | read-only per-section hash of the benchmark environment (`checkout images containers volumes networks gpuqp bench host`); compare with `diff` |

States: `RUNNING`, `ORPHANED` (lock held, supervise gone; `stop --now` clears), `DONE`, `FAILED`, `BLOCKED` (disk
floor), `STOPPED`, `CLOSED`, `INCOMPLETE` (rebooted or killed). NOTE shows `stalled Nm` when the newest cell log is
older than `GPU_QP_STALL_MIN` (30).

- **Choosing the run:** `--run NAME`, else `GPU_QP_RUN`, else the lock holder, else the `bench/current` link
  (`start` sets it; the role never does). `pilot` is the bench root itself; other names are `bench/NAME`
  (lowercase, digits, `-`, up to 31 chars; not `pilot`, `current`, `out`, `lib`).
- **Run tree:** `bench/<run>/` holds `phases`, `lib/` (helper snapshot; a run without it is legacy and read-only to
  `start`), `supervise.{log,out,done}`, `stop.request`, `out/` (tables, rebuilt per phase), and per phase
  `state.tsv`, `phase.log`, driver logs, sampler CSVs, lane cell logs. A cell's `<cell>.gen/` mounts as `gen/`.
  Re-extract by hand: `python3 <run>/lib/extract.py <run> <run>/out`.
- **Lock:** `bench/.lock` (holder in `bench/.active`) blocks `test gate sync pull build check run py matrix scan`
  (`benchmark run in progress`) because they disturb timings. `--help` and `matrix --list` are exempt;
  `GPU_QP_IGNORE_RUN=1` overrides.
- **Lane matrix:** `lanes.tsv` in the helper dir, one row per phase/lane/cell group: `phase lane service extra_args
  basis seeds molecules budget init step` (tab-separated, `-` empty; `budget` is `N` iterations or `conv:N`
  evaluations; equal `step` lanes run concurrently). Columns are frozen; a run reads its own snapshot. `bench.env`
  (from role variables) and the `GPU_QP_*` defaults in `env.sh` set the rest.
- **Host record:** the first `start` writes `<run>/host` (kernel, driver, nvidia-ctk, docker). The `host` preflight
  row FAILs on a difference; `--allow-host-change` accepts it (logged, appended to `host.changes`).
- **Stack restore:** after a clean power-off, `restart: on-failure` containers that exited 0 (`ml-redpanda-connect`)
  stay down. `start` runs `docker start` on stopped `GPU_QP_STACK_SERVICES` containers of project `ml` and waits up
  to `GPU_QP_STACK_WAIT_SEC` (120); never `compose up`. A missing container still fails the `stack` row.
- **Resume rules:** `resume` starts every `STOPPED`/`ORPHANED`/`INCOMPLETE` run with cells left, oldest first; a
  queued run starts only after one ended `DONE` or `FAILED`. It refuses while a cap is armed, runs are queued, a
  non-run holds the lock, or another `resume` runs. Typical: `gpu-qp stop --by "fri 20:30"`, then `gpu-qp resume`
  after power-on.

### Kernel pin

An unattended kernel upgrade without an NVIDIA module broke a pending run (2026-10-25). `gpu_qp_kernel_guard`
(default `true`) installs `gpu-qp-kernel-guard.timer` (1 min after boot, then hourly) and a drop-in running the
guard before `apt-daily-upgrade`. With managed runs pending (`RUNNING`, or resumable with cells left), it:

- selects the kernel of the oldest pending run's `host` record (else `bench/kernel.pin`, else the running kernel),
  requires `/boot/vmlinuz-K` and an NVIDIA DKMS module under `/lib/modules/K/updates/dkms`, else logs an error and
  changes nothing;
- sets a marked `GRUB_DEFAULT` in `/etc/default/grub` (`update-grub` only on change);
- writes `/etc/apt/apt.conf.d/52gpu-qp-kernel-pin` adding kernel, headers, nvidia, libcuda packages to
  unattended-upgrades' `Package-Blacklist` (manual `apt` still works);
- writes `bench/kernel.pin`, shown by `status`.

With nothing pending it removes the pin and resets `GRUB_DEFAULT` only if the marker is present. It never reboots.
`journalctl -u gpu-qp-kernel-guard`; `gpu_qp_kernel_guard: false` removes the timer and the pin.

### Other stacks

The `start` preflight fails its `other-stack` row while any compose project besides `ml` and this tool's own runs,
because a scratch copy of the stack disturbs the timings. `fingerprint` includes such a stack: take one before it
comes up and one after it is gone, and compare.

### Deploying while a run is live

The deploy refuses to run over a benchmark run: a guard (tag `always`) fails when the lock is held or a `supervise`,
`phase` or `lane` script runs. `--skip-tags bench-guard` skips it; use only when the run is dead. Teardown refuses
while the lock is held and refuses to delete run trees unless `gpu_qp_teardown_discard_bench: true` (copy off with
`gpu-qp fetch --run NAME --full` first).

The guard covers the gpu-qp play only; `playbooks/site.yml`'s base play (chrony, firewall, exporters) can reload ufw
or restart services under the cells. During a run use `--limit '!gpu_qp'` for fleet runs and apply gpu-qp tags only
when `gpu-qp runs` shows no `RUNNING`/`ORPHANED` row.

### First run on a fresh host

1. `gpu-qp pull`, then `scripts/ml-setup.sh` in the checkout with a `.env` from `.env.ml.example`.
2. `gpu-qp build`, and the CPU image: `docker build -f docker/Dockerfile.cpu -t quantum-pipeline:cpu .`
3. `docker compose -p ml --env-file .env -f compose/docker-compose.ml.yaml -f /usr/local/lib/gpu-qp/override.yml up -d`
4. `gpu-qp start --check` until all `ok`, then `gpu-qp start --run NAME PHASE...`.

For a host that ran the benchmark by hand, wait for the old run to finish and copy its data off before the first
deploy; then per legacy run: create `bench/<run>/lib/` with `lanes.tsv` copied in, write `bench/<run>/phases`
(and `supervise.done` for a run stopped by hand), point `bench/current` at it, and remove the old hand-copied
scripts from `bench/`. The pilot tree (`A A2 B C H S out`) stays as run `pilot`.

### Open limits

- The ML stack's Prometheus export path is unverified; the benchmark reads the JSON export
  (`MONITORING_EXPORT_FORMAT=json`).
- Fixed budgets (A, B, C) starve finite-difference Aer lanes to 10-40 optimiser steps; only the convergence phases
  (A2, H, C2, C2H) give converged energies. Convergence rows are capped (`conv:18000`).
- No host-side alerting: a stalled, `BLOCKED` or `FAILED` run is visible only to a poller of `gpu-qp runs` (the
  notification key is root-only).
- One card per worker: the override defines `quantum-pipeline-gpu1/-gpu2` by hand, while the role's
  `gpu_qp_worker_device` applies to both services, so pinning one card per worker needs one service block per device.
- The ML stack's `.env` is hand-edited (`S3_ENDPOINT`, region, key); Garage stays at `profiles: [disabled]`.
- The build fingerprint ignores the exported requirements hash, so a relock alone does not rebuild.
- `status --pipe/--airflow/--iceberg` have no per-call timeout on `docker exec`/`compose ps`; a daemon that hangs
  there still blocks the section.
- A `phase.log` ends `PHASE_STOPPED` after a graceful stop, so a poller grepping `PHASE_DONE` waits forever (use
  `gpu-qp runs`).
- `matrix --list` writes the case list to stderr, not stdout.
- The docs step of `gate` cannot date a page that is in no commit yet; `mkdocs --strict` then fails on the warning.
- `test`, `gate`, `build` and `matrix` have one `--detach` slot per kind: a second session's `test --detach` is
  refused while one runs. Attached runs have no such limit.

`dump_versions.py`, plotting and the pollers live in the workstation's benchmark scripts; the GPU host has no
plotting stack.

## Deploy and teardown

```bash
ansible-playbook -i inventory/production playbooks/site.yml --limit gpu-station --tags gpu-qp --ask-vault-pass
ansible-playbook -i inventory/production playbooks/gpu-qp-teardown.yml --limit gpu-station -e gpu_qp_teardown_confirm=true
```

`--tags gpu-qp` skips the base play (`hosts: all:!honeypot`) where `prometheus-exporters` installs Node Exporter;
the gpu-qp play runs the firewall role itself. To (re)install Node Exporter, run `site.yml --limit gpu-station`
without the tag.

Teardown removes the stack, wrapper and local image but keeps the NVIDIA driver and toolkit.
`-e gpu_qp_teardown_keep_image=true` also keeps the image (a rebuild compiles qiskit-aer, ~40 min).

## Testing

```bash
cd roles/gpu-qp
molecule test -s default                # real validate.yml + data.yml + compose render + bench suite
molecule test -s fail-fast-validation
molecule test -s teardown
bash tests/bench/run.sh                 # benchmark commands against fake docker/nvidia-smi/curl, ~2 min; incl. test_tool.sh, test_help.sh
```

The dispatcher's help index, per-command help, usage errors and exit codes are asserted in
`molecule/default/verify/render.yml` (and the lock refusals in `guard.yml`); the lib's usage errors in
`tests/bench/test_help.sh`. `tests/bench/test_tool.sh` (4 s) runs the dispatcher itself against a fake Docker: a real
worktree through `qp-tree` into `test`, `gate`, `sync`, `py`, `wait`, `log`, `matrix` and `info`. To look at the
rendered dispatcher without a host, render `templates/gpu-qp.sh.j2` with the role defaults and run `gpu-qp help`,
`gpu-qp COMMAND -h` and a wrong call: they need neither Docker nor a GPU.

Deploying only the dispatcher and the helpers (safe while a campaign runs; the full play refuses): `ansible-playbook
-i inventory/production/hosts.yml playbooks/site.yml -l gpu-station --tags data --skip-tags bench-guard`, with
`--check --diff` first. It reports three changed tasks after a change to the tool: the helpers, `bench.env` and the
host tool. `gpu-qp fingerprint` before and after differs in `gpuqp` only.

`tests/bench/golden/argv.txt` holds every cell's compose command line; a lane-script change that alters it fails
`test_golden.sh`. Molecule cannot exercise the driver, toolkit, image build or GPU smoke test; those run on a real
host via `post_deploy_validate.yml`.
