# Claude Code Development Guidelines

Development principles for this Ansible-based infrastructure deployment
system. These are enforced standards -- new code must follow them, and
existing violations should be fixed when encountered.

## Repo Orientation

```
inventory/production/   hosts.yml, group_vars/, host_vars/, vault.yml.example
playbooks/              site.yml (fleet), per-stack plays, per-role *-teardown.yml
                        (incl. restic-teardown.yml, backup-teardown.yml),
                        bootstrap.yml (creates the Ansible connection user on a new host)
roles/                  common os hardware firewall prometheus-exporters  (base)
                        dns automation media gpu-qp monitoring            (stacks)
                        restic backup supervisor                          (backup)
                        honeypot honeybench alloy                         (dnf hosts)
scripts/                per-role host tooling: validate-clean.sh / validate-deploy.sh
                        (scripts/dns, automation, media, gpu-qp, restic,
                        supervisor), media pipeline helpers and tests, honeypot
                        helpers
docs/                   flat topic docs + sections testing/, backup/, monitoring/;
                        docs/wip/ holds gitignored drafts
.woodpecker/            lint.yaml, test.yaml
.config/molecule/       base config every scenario merges, fail-fast.yml, shared/ test helpers
```

Driving the GPU test host: read "Driving gpu-qp" at the top of `roles/gpu-qp/README.md`, then `ssh gpu 'gpu-qp help'`.

### Reference implementation

**`roles/dns` is the refactored reference role.** Role structure, fail-fast
validation, post-deploy validation, teardown, molecule scenarios, and the
host-check scripts there are the current standard. Several older roles
predate the refactor -- when they conflict with dns patterns, follow dns
and treat the old pattern as a refactor target, not a precedent.

**The step-by-step recipe for building or refactoring a role is
`docs/role-recipe.md`** -- start there for any new role or refactor; this
file holds the standards it builds on.

## Core Principles

### 1. No Redundancy

- **Single Source of Truth**: Common functionality must be centralized in shared roles
- **DRY Principle**: Never duplicate code, tasks, or configuration
- **Common Roles**: Use `roles/common/tasks/` for shared functionality (Docker,
  packages, network facts, syncthing, ntfy, board tuning - Wi-Fi power
  save, zram, journald limits, etc.). `roles/common/README.md` lists every
  task file with its `common_*` inputs; read it before writing a new helper
- **Task inputs**: common task contracts use `common_*` variables (for
  example `common_package_cache_valid_time`, `common_stack_uid` /
  `common_stack_gid` published by `stack_user_ids.yml`); the firewall role's
  per-host port list is `firewall_common_ports`
- **Consolidated Templates**: Reuse templates and configuration patterns across roles
- **Cross-role invocation**: Roles invoke common tasks with role-specific
  variables via `include_role: name=common tasks_from=<task>`

### 2. Fail-Fast Validation

- **No Defaults**: Never use `| default()` for internal configuration -- force explicit configuration
- **Pre-deployment Validation**: Validate all required variables and dependencies before deployment
- **Required Variables**: Use validation tasks to ensure critical variables are set
- **Explicit Configuration**: All configuration must be intentionally set, not assumed
- **Acceptable exceptions**: See "Acceptable Default Patterns" section below

### 3. Generalized Roles

- **Role Abstraction**: Create roles that work across multiple hosts and scenarios
- **Parameterization**: Use variables to make roles flexible and reusable
- **Common Tasks**: Extract common patterns into shared task files
- **Scalable Design**: Design roles to work with 1 host or 100 hosts

### 4. No Hardcoding

- **Dynamic Detection**: Use Ansible facts for system information (IPs, interfaces, architecture), always
  as `ansible_facts.<name>`: `inject_facts_as_vars` is off in `ansible.cfg` and in Molecule
- **Variable References**: Use variables for all configuration values
- **Network Facts**: Use `primary_interface`, `primary_ip`, `host_ip_cidr`,
  `primary_network_cidr` instead of hardcoded values (set by `common/tasks/network_facts.yml`)
- **Localhost binding is not hardcoding**: `127.0.0.1` in port bindings for
  management interfaces is intentional security, not a hardcoding violation

### 5. Security First

- **Principle of Least Privilege**: Minimal access and permissions
- **Container Isolation**: Use Docker user namespace mapping (`userns-remap: default`)
- **Interface Binding**: Bind management interfaces to localhost only
- **Authentication Required**: No unauthenticated access to management interfaces
- **Checksum Verification**: Verify checksums (SHA256) for all downloaded binaries
- **No curl|bash**: Never use `curl | bash` for installation -- use package managers or verified binary downloads with checksums
- **Scoped sudoers**: NOPASSWD entries must list specific subcommands, never wildcards like `/usr/bin/restic *`
- **Vault for secrets**: All secrets use `vault_` prefixed variables stored in ansible-vault encrypted files

### 6. Resilient Deployments

- **Block/rescue for critical operations**: Wrap destructive or complex steps in `block`/`rescue` with rollback logic
- **No dead handlers**: Every handler must be notified by at least one task. Remove unused handlers.
- **Idempotent operations**: All tasks must be safe to re-run
- **Health checks**: Post-deployment validation for every service

---

## Variable Naming Conventions

Follow the `{role}_{descriptive_name}` pattern consistently:

```yaml
# Ports: {role}_{service}_port
automation_traefik_web_port: 80
monitoring_grafana_port: 3000

# Paths: {role}_{purpose}_path or {role}_stack_home
automation_stack_home: "/home/automation/automation-stack"
monitoring_data_path: "/var/lib/monitoring"

# Feature flags: {role}_{feature}_enabled
dns_auto_updates_enabled: true
prometheus_exporters_node_exporter_enabled: true

# Subdomains: {role}_subdomain_{service}
automation_subdomain_traefik: "traefik"
automation_subdomain_vaultwarden: "vaultwarden"

# Vault secrets: vault_{descriptive_name}
vault_domain_name: "example.com"
vault_grafana_admin_password: "..."
vault_restic_automation_password: "..."

# Lists: {role}_{descriptive}_directories or {role}_{descriptive}_list
media_library_directories:
  - music
  - downloads
```

## Variable Management

```yaml
# [FAIL] Wrong - uses defaults
pihole_interface: "{{ primary_interface | default('eth0') }}"

# [OK] Correct - explicit, will fail if undefined
pihole_interface: "{{ primary_interface }}"
```

### Inventory Variable Hierarchy

Variables are resolved in this priority order (highest wins):

1. **host_vars/{hostname}.yml** -- Host-specific overrides
2. **group_vars/{group}.yml** -- Group-level settings (services, prometheus)
3. **group_vars/all/*.yml** -- Global defaults (all.yml, backup.yml)
4. **roles/{role}/defaults/main.yml** -- Role defaults (lowest priority)

```
inventory/production/
  hosts.yml                       # Host definitions and group membership
  group_vars/
    all/all.yml                   # Global: domain, timezone, docker version
    all/backup.yml                # Global: backup user, Storage Box connection
    services.yml                  # Service hosts: common systemd, backup, SSD
    prometheus.yml                # Monitored hosts: exporter config
    vault.yml.example             # Template for the vault-encrypted file
  host_vars/
    dns.yml                       # DNS host (Pi-hole)
    pi-automation.yml             # Automation-specific: traefik, subdomains
    pi-test-media.yml             # Disposable media staging/test Pi
    media.yml                     # Media stack host (navidrome, beets, yt-dlp)
    debian-monitoring.yml         # Monitoring-specific: grafana, prometheus
    supervisor-wyse.yml           # Dell Wyse backup supervisor (roles/supervisor)
    station-arch.yml              # Workstation
    portable.yml                  # Gentoo laptop; cron-scheduled restic job
    gpu-station.yml               # GPU research host (gpu-qp)
    centos-honeypot.yml           # Honeypot VPS
    honeybench.yml                # Benchmark VM
```

## Acceptable Default Patterns

While `| default()` is banned for internal config, these patterns are acceptable.
Every `| default()` in committed code should be one of these -- if it is not,
it is a bug (`/comment` and `/audit` flag it):

### `| default(omit)` for Optional Module Parameters

```yaml
# [OK] - Ansible omit pattern for optional systemd/docker constraints
memory_limit: "{{ item.memory_max | default(omit) }}"
cpu_quota: "{{ item.cpu_quota | default(omit) }}"
```

This tells Ansible to skip the parameter entirely if undefined, which is
different from providing a fallback value.

### `| default()` on External API Responses

```yaml
# [OK] - Protects against unpredictable external data
msg: "{{ api_result.json.errors | default('Unknown error') }}"
version: "{{ traefik_api.json.version | default('Unknown') }}"
```

External APIs may return unexpected structures. These defaults are diagnostic
safety, not configuration defaults.

### `| default()` on Registered Results from Skipped Tasks

```yaml
# [OK] - Skipped tasks don't register results
loop: "{{ template_test_result.results | default([]) }}"
when: not item.failed | default(false)
```

When an Ansible task is skipped (via `when:`), its registered variable may not
exist. These defaults handle that structural reality.

### `| default(false)` on Cross-Role Feature Flags

```yaml
# [OK] - Flag owned by another role whose defaults aren't loaded here
when: common_syncthing_enabled | default(false) | bool
```

Under tag-scoped runs (e.g. `--tags dns`) or standalone playbooks, the play
that applies the owning role can be filtered out entirely, so its
`defaults/main.yml` never loads and the flag is legitimately undefined. The
default must mirror the flag's own default in the owning role -- never invent
a value it wouldn't use.

---

## Comments and Documentation Standards

The `name:` field is the documentation; Ansible prints it at runtime. A comment
must earn its place by explaining a constraint the `name:` cannot carry:

- **Explain WHY, not WHAT.** Good: ordering constraints, external-tool quirks,
  idempotency guards, rollback rationale. Bad: restating the task name, the
  module, or the filename.
- **No file-header restatements** (`# DNS role tasks`) -- the path says it.
- **No day-X history notes** ("this used to be X", "moved to Y in commit Z") --
  describe the current truth only.
- **No LLM-directed prose** -- comments are for humans maintaining this repo.
- Every `| default()` must be (or cite) an Acceptable Default Pattern above;
  every `ignore_errors: true` needs a rationale comment.
- Jinja2 templates: comment only non-obvious branching or a value's non-obvious source.
- Molecule sandbox-constraint comments are load-bearing but rot fast -- keep them
  matching current truth.

Run `/comment roles/<role>/` to audit a scope.

Docs live flat in `docs/{topic}.md`. The one nested section is `docs/testing/`
(`index.md` + per-topic pages) -- testing outgrew a single file. Role internals
belong in role comments + `roles/{role}/README.md`, not new docs files.

---

## Docker Compose Patterns

Roles define services as dictionaries in `defaults/main.yml` and invoke the
common builder:

```yaml
- name: Build Docker Compose file
  ansible.builtin.include_role:
    name: common
    tasks_from: build_docker_compose
  vars:
    compose_file_path: "{{ automation_stack_home }}/docker-compose.yml"
    compose_file_owner: "{{ ansible_user }}"
    compose_file_group: "{{ ansible_user }}"
    stack_name: "automation"
    compose_services: "{{ automation_compose_services }}"
    compose_networks: "{{ automation_compose_networks }}"
    compose_volumes: "{{ automation_compose_volumes }}"
```

### Required Practices

- **Resource limits**: Every container must have memory/CPU limits and
  reservations based on `hardware_limits` (set by the `hardware` role from
  the host's `device_type`)
- **Localhost binding**: Management ports bind to `127.0.0.1`, not `0.0.0.0`
- **User namespace**: Run containers as `{{ ansible_uid }}:{{ ansible_gid }}` where possible
- **Read-only mounts**: Use `:ro` suffix for volumes that don't need writes
- **Image tags: pinned, or floating under Watchtower**: A floating tag
  (`:latest`, or a major/minor tag) is allowed only when the service carries the
  `com.centurylinklabs.watchtower.enable=true` label, so updates are
  deliberate and ntfy-reported. Everything else pins an explicit version.
  Stateful services with one-way migrations need a backup before Watchtower's
  sweep (see `media_navidrome_backup_schedule`).
- **userns-remap preservation**: When modifying `/etc/docker/daemon.json`,
  always use `combine()` to merge, never overwrite. Verify the `userns-remap`
  key is preserved after writes.

---

## Backup Integration

`roles/restic` is the single restic engine: one hardened template unit
(`restic-job@<job>`), one script, per-job data in `/etc/restic/<job>.*`.
A stack role wires its data in by passing one job:

```yaml
- name: Configure the off-site restic backup
  ansible.builtin.include_role:
    name: restic
    tasks_from: job
    apply:
      tags: [backup]                           # include_role tags do not reach inner tasks
  vars:
    restic_job:
      name: my-service                         # unit instance, --tag, legacy backup-<name>
      repository: "{{ my_service_restic_repository }}"
      password: "{{ my_service_restic_password }}"   # vault_restic_my_service_password
      schedule: "*-*-* 03:00:00"
      timeout: 2h
      memory_max_mib: 1024
      retention: { daily: 14, weekly: 8, monthly: 12, yearly: 3 }
      sources: ["{{ my_service_stack_home }}", "{{ my_service_data_path }}"]
      excludes: ["*.log"]
      fresh: [{ path: "{{ my_service_dump_dir }}", max_age_hours: 12 }]  # optional
  when: my_service_restic_enabled
  tags: [backup]
```

Hosts with no owning stack role list jobs in host_vars `restic_jobs` and
get the role from a play (station-arch: `workstations` in site.yml). A new
repository needs `-e restic_init_repository=true` once; nothing else ever
creates one. Each run notifies via ntfy; `restic-freshness.timer` alerts after
boot and daily when a job has no good snapshot within `max_age_hours` or was
interrupted; prune and `check` run weekly. Inspect or restore with
`restic-job exec <job> snapshots|restore ...`. Job schema and operator
commands: `roles/restic/README.md`.

The dns Pi cannot run the engine. It keeps a local Teleporter snapshot
shared over Syncthing; `roles/supervisor` on supervisor-wyse pulls it off-site.
`roles/backup` keeps only its teardown, run by `playbooks/backup-teardown.yml`.

---

## Monitoring Integration

1. Add the host to the `prometheus` group in `inventory/production/hosts.yml`
2. Set required variables in host_vars:

```yaml
prometheus_role: "my-service"
device_type: "rpi4b"

# Enable exporters as needed
prometheus_exporters_node_exporter_enabled: true
prometheus_exporters_pi_hardware_metrics_enabled: false  # Only for ARM hosts
prometheus_exporters_pihole_exporter_enabled: false  # Only for DNS hosts
```

3. The `prometheus-exporters` role handles the rest: user creation, binary
   download (with checksum verification), systemd services, firewall rules,
   and health checks.

---

## Testing and CI/CD

The canonical testing documentation is `docs/testing/`:

- `index.md` -- the four-tier model (lint -> molecule -> staging Pi -> scoped
  production), current coverage, CI status, and the bug list that justified
  the test rebuild
- `molecule-standard.md` -- the codified Molecule standard and the step-by-step
  recipe for rebuilding a role's tests (`roles/dns/molecule/` is the reference)
- `beyond-molecule.md` -- the staging-Pi cycle, scoped production, verifier
  alternatives, secrets policy
- `operations.md` -- pre-commit hooks, manual procedures

### Binding Molecule rules (details in docs/testing/molecule-standard.md)

- **Converge runs the real role** (or its real container-safe task files via
  `include_role: tasks_from`) -- never hand-copied fixtures. Tautological
  converge is why the January 2026 handler-casing regression shipped green.
- **Idempotence is mandatory.** Fix `changed_when`; never exclude a failing
  task. Reasoned `molecule-idempotence-notest` tags are only for tasks a
  container physically cannot converge (e.g. chrony without CAP_SYS_TIME).
  Fail-fast scenarios alone skip idempotence (`.config/molecule/fail-fast.yml`,
  added by the runner): their cases only run `validate.yml`, so a second
  pass proves nothing.
- **Fail-fast scenarios include the real `tasks/validate.yml`** per case and
  assert the failure names the exact variable/condition. A rescue accepting any
  failure is a false-positive factory.
- **Converge and verify are separate processes** -- cross-phase results go
  through marker files (`force: false`), not `set_fact`.
- **Verify asserts on role output** (deployed script contents/modes/ownership,
  cron entries), not files converge wrote for the test.
- Templates referenced by included task files require `include_role:
  tasks_from`; raw `include_tasks` paths lose `role_path` context.
- Deploy + teardown in one scenario: `meta: flush_handlers` between phases.

A rebuilt role ships `default`, `fail-fast-validation`, and (when it has a
teardown) a `teardown` scenario. Older roles still carry pre-refactor,
fixture-based scenarios; rebuild before extending them.

### CI (Woodpecker on Codeberg)

1. **lint.yaml** -- every push: ansible-lint, yamllint, markdownlint, shellcheck, syntax checks
2. **test.yaml** -- Molecule under Podman, one matrix step per role; the
   matrix list is the source of truth. Each step runs
   `scripts/molecule-test.sh <role>`, the same runner as `just test`. A
   scenario a runner cannot host carries a `ci-skip` file with the reason.
   Add a role to the matrix once its tests follow the standard.

- Failures must fail the pipeline -- no `|| true` on molecule steps
- Line length limit: 120 characters (enforced by yamllint)

### Staging host cycle (tier 3)

Containers cannot prove what a real Pi can. Before touching production,
run the staging cycle documented in docs/testing/beyond-molecule.md
(teardown -> validate-clean.sh -> deploy -> validate-deploy.sh) and add a
`scripts/{role}/validate-*.sh` pair for new roles with hardware-coupled
behavior.

---

## Teardown Playbook Pattern

Every teardown playbook (`playbooks/dns-teardown.yml` is the reference):

1. Gate on the role's own confirm flag (`dns_teardown_confirm | default(false)`
   is an acceptable cross-role flag default -- the playbook never loads role
   defaults) and refuse any host the inventory marks `teardown_protected: true`
   (`common/tasks/teardown_guard.yml` does both).
2. Set a shared `teardown_confirmed: true` fact -- the single gate every
   included teardown task file checks.
3. Include the real teardown task files; nothing may remove state outside a
   confirmed run.
4. End with self-verification: assert artifacts gone and ports free, so a
   partial teardown fails loudly instead of poisoning the next test run.

---

## Adding New Roles

Full recipe: **`docs/role-recipe.md`** -- reusability-first inventory,
directory layout, variable/task conventions, lifecycle files, tests.
Checklist summary:

Checklist for adding a new service role:

1. **Check common roles first** -- does the functionality already exist in
   `roles/common/tasks/`? Reuse it.
2. **Create the role structure:**

   ```
   roles/{new-role}/
     defaults/main.yml      # All configurable variables (no | default() usage)
     handlers/main.yml      # Only handlers that are actually notified
     meta/main.yml          # Role dependencies
     tasks/
       main.yml             # Entry point: validate -> setup -> deploy -> verify
       validate.yml         # Fail-fast variable validation (include common unified_validation)
       post_deploy_validate.yml  # Health checks
     templates/             # Jinja2 templates
     molecule/              # Per docs/testing/molecule-standard.md
   ```

3. **Follow the dns role's main.yml shape**: os/hardware discovery -> network
   facts -> validate.yml -> packages -> service setup (block/rescue where
   destructive) -> optional features -> firewall -> post_deploy_validate.yml
4. **Add to inventory**: host_vars, group membership, firewall ports
5. **Add to playbooks/site.yml** with appropriate tags
6. **Add Molecule scenarios** per docs/testing/molecule-standard.md, then add
   the role to the matrix in `.woodpecker/test.yaml`
7. **Wire backup** by passing a job to `include_role: restic tasks_from: job` (with `apply: tags`)
8. **Wire monitoring** by adding to the `prometheus` group

### Adding New Hosts

1. Add to `inventory/production/hosts.yml` with appropriate groups, then create
   the connection user with `playbooks/bootstrap.yml`
2. Create `host_vars/{hostname}.yml` with all required variables (no defaults)
3. Add to the `prometheus` group for monitoring
4. Wire its backup: a stack role's restic job, or `restic_jobs` in host_vars
5. Set `device_type`, `prometheus_role`, and exporter flags

---

## Validation Requirements

Every role validates pre-deployment via `common/tasks/unified_validation.yml`
(see `roles/dns/tasks/validate.yml` for the wiring):

- Required variables defined in host_vars or group_vars
- Vault placeholder detection (refuse deploying with example values)
- Network interface existence, OS/architecture support
- Conditional guards: variables needed only when a feature is enabled
  (`common_ntp_allowed_networks` non-empty when NTP serving is on)

Post-deployment, `post_deploy_validate.yml` proves service health directly
(endpoints respond, blocking actually works, timers active) rather than
inferring from side effects.

---

## Error Handling

- Use `failed_when` for expected failure conditions
- Use `ignore_errors: true` sparingly and always with a rationale comment
- Implement `block/rescue` for critical deployment steps (e.g. Pi-hole installation)
- Rollback logic in rescue blocks should use `ignore_errors: true` since the
  system may be in an inconsistent state

---

## Maintenance Guidelines

### Refactoring Existing Code

1. Identify redundant patterns across roles; extract to shared roles
2. Remove `| default()` and add explicit validation
3. Replace hardcoded values with dynamic facts
4. Remove dead handlers (not notified by any task)
5. Add `block/rescue` around critical operations that lack rollback
6. Rebuild the molecule scenarios on the dns pattern (docs/testing/molecule-standard.md)

### Version Control

- Commit frequently with descriptive messages
- Tag major changes and refactoring milestones
- Document breaking changes that require configuration updates

---

**Remember**: If you're about to copy-paste code or add a default value, stop
and think about how to make it reusable and explicit instead.
