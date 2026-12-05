<!-- markdownlint-disable MD033 MD041 -->
<h1 align="center">cloud</h1>

<div align="center">

[Codeberg](https://codeberg.org/piotrkrzysztof/cloud) &middot;
[GitHub mirror](https://github.com/straightchlorine/cloud) &middot;
[fleet](https://codeberg.org/piotrkrzysztof/fleet)

[![CI](https://ci.codextechnologies.org/api/badges/2/status.svg)](https://ci.codextechnologies.org/repos/2)
[![ansible-core](https://img.shields.io/badge/ansible--core-2.17--2.21-1A1918?logo=ansible)](https://docs.ansible.com/)
[![Molecule](https://img.shields.io/badge/tests-molecule%20%2B%20podman-blue)](https://ansible.readthedocs.io/projects/molecule/)

Ansible definitions for the homelab: <br/>
Raspberry Pi service hosts, a monitoring VM, a GPU box and an internet-facing SSH honeypot.

</div>

## Architecture

```mermaid
graph LR
    subgraph lan["Home network - OPNsense"]
        subgraph svc["services VLAN 192.168.20.0/24"]
            dns["dns - Pi Zero 2 W<br/>Pi-hole + Chrony"]
            media["media - Pi 3B<br/>Navidrome + yt-dlp + beets"]
            auto["pi-automation - Pi 4B<br/>Vaultwarden + Firefly III"]
            mon["debian-monitoring<br/>Prometheus + Grafana + Loki"]
        end
        gpu["gpu-station<br/>quantum-pipeline VQE"]
        sup["supervisor-wyse - Dell Wyse<br/>restic pull + watchdog"]
    end

    sbx[("Hetzner Storage Box")]
    hp["centos-honeypot - Hetzner VPS<br/>Cowrie + honeywatch"]
    fleet["fleet cluster - Hetzner k3s<br/>Loki + Prometheus"]

    mon -.->|scrapes| dns & media & auto & gpu
    dns -.->|read-only export pull| sup
    sup ==>|restic| sbx
    hp -.->|Alloy, tailnet| fleet
```

Every host is in `inventory/production/hosts.yml`. `playbooks/site.yml` brings up
the whole fleet, one play per stack; a single host or stack is reached with
`--limit` and its tag (see Quick start). `media`, `honeypot` and `honeybench` also
have standalone playbooks, and the stacks that own removable state have a teardown
play.

The Pi hosts sit on the services VLAN behind OPNsense. Their stacks publish plain
HTTP on the LAN; TLS terminates at a central reverse proxy that is not managed here.

The honeypot is a VPS that Ansible reaches over the Headscale tailnet only, and
its logs and metrics travel the same way.

The Kubernetes side - the Hetzner and OCI clusters, the Talos node - lives in
[fleet](https://codeberg.org/piotrkrzysztof/fleet).

## What it does

- Runs Pi-hole and a Chrony NTP server on a Pi Zero 2 W
- Runs a music pipeline on a Pi 3B: yt-dlp playlist downloads, beets tagging
  against MusicBrainz, Navidrome streaming and an interactive library review
- Runs Vaultwarden and Firefly III with MariaDB on a Pi 4B, kept current by Watchtower
- Defines a Prometheus, Grafana, Loki and Alertmanager stack for a Debian VM
  (experimental, never deployed), scraping node,
  Docker, Pi-hole and NVIDIA exporters
- Prepares a GPU host for [quantum-pipeline](https://github.com/straightchlorine/quantum-pipeline)
  benchmark runs, and holds the kernel and NVIDIA stack while one is pending
- Backs up the fleet to a Hetzner Storage Box: restic push jobs on the hosts
  that can run the engine, and a read-only pull of the dns Pi's export by
  `supervisor-wyse`
- Hardens the CentOS Stream 10 VPS behind
  [honeywatch](https://github.com/straightchlorine/honeywatch): tailnet-only admin
  SSH, SELinux, firewalld, unattended updates

## Quick start

Prerequisites: Python 3, [just](https://github.com/casey/just), Podman for the
tests, and the vault password.

```bash
just setup                    # venv, dependencies, collections, git hooks
just lint                     # ansible-lint + yamllint
just syntax                   # syntax-check every playbook
just test                     # molecule, every scenario; just test media [scenario]
just iterate media default    # converge + verify on a live container while fixing
just deploy                   # playbooks/site.yml - the whole fleet
just deploy-service media     # playbooks/media.yml, asks first
```

Or straight to Ansible, limited to one host and one stack:

```bash
ansible-playbook -i inventory/production/hosts.yml playbooks/site.yml \
  --limit media --tags media --ask-vault-pass
```

The honeypot has its own play, `playbooks/honeypot.yml`, run from a machine on the
tailnet. Teardowns are plays as well:
`playbooks/{dns,media,automation,gpu-qp,honeybench,restic,backup}-teardown.yml`.

## Roles

| Role | What it is |
|---|---|
| `common` | The base every host gets: packages, Docker, network facts, stack snapshots, ntfy, Syncthing, board tuning |
| `os` | Normalises OS and CPU facts (`os_*`), so roles validate instead of assuming |
| `hardware` | Resource limits for every container, from the host's `device_type` |
| `firewall` | UFW rules |
| `dns` | Pi-hole + Chrony NTP |
| `media` | Navidrome + yt-dlp + beets pipeline |
| `automation` | Vaultwarden + Firefly III + MariaDB + Watchtower |
| `monitoring` | Prometheus + Grafana + Loki + Alertmanager (experimental, never deployed) |
| `prometheus-exporters` | Pinned Node Exporter, Pi hardware textfile metrics and the Pi-hole exporter; Docker metrics come from cAdvisor in `common` |
| `gpu-qp` | GPU host for quantum-pipeline: driver, container toolkit, benchmark tooling |
| `honeypot` | The honeywatch VPS: sshd, firewalld, SELinux, updates, image pruning |
| `alloy` | Grafana Alloy: the journal and host metrics to the fleet cluster over the tailnet |
| `honeybench` | CentOS Stream 10 VM for benchmarking honeywatch |
| `restic` | The restic engine: one hardened unit per backup job |
| `supervisor` | The backup supervisor: read-only sshfs pulls wired to `roles/restic` jobs, plus a repository freshness watchdog |
| `backup` | Teardown of the retired coordinator only |

`roles/dns` is the reference role: structure, fail-fast validation, post-deploy
checks, teardown and Molecule scenarios. Where an older role does it differently,
`dns` wins.

## Hosts and groups

| Group | Hosts | Drives |
|---|---|---|
| `fleet` | `services`, `monitoring`, `backup_primary`, `gpu_qp` | the Debian-family hosts that get the base plays (`common`, `firewall`, `prometheus-exporters`) |
| `services` | `dns_servers`, `music`, `automation` | the stack plays and the exporter fleet |
| `dns_servers` | `dns` | the dns play |
| `automation` | `pi-automation` | the automation play |
| `music` | `media`, `pi-test-media` | the media play; `pi-test-media` is disposable staging |
| `monitoring` | `debian-monitoring` | the monitoring play |
| `prometheus` | `services`, `backup_primary`, `gpu_qp`, `station-arch` | Node Exporter and scrape targets |
| `gpu_qp` | `gpu-station` | the GPU host play |
| `backup_primary` | `supervisor-wyse` | Debian base plays and the backup supervisor (`roles/supervisor`) |
| `workstations` | `station-arch`, `portable` | the restic play; Arch and Gentoo, so outside `fleet` |
| `opnsense` | `firewall` | no play targets it |
| `honeypot` | `centos-honeypot` | `playbooks/honeypot.yml`; outside `fleet` (CentOS, no apt or ufw) |
| `bench` | `honeybench` | `playbooks/honeybench.yml`; outside `fleet` |

## Configuration

Secrets live in `inventory/production/group_vars/all/vault.yml`, which is
gitignored; start from
[vault.yml.example](inventory/production/group_vars/vault.yml.example). Every
deploy needs `--ask-vault-pass`. Per-host settings go in
`inventory/production/host_vars/<host>.yml`.

Required variables have no defaults. A missing one fails the pre-deploy
validation instead of deploying something half-configured.

## Testing

Every role validates before it deploys - required variables, vault placeholders,
interfaces, OS and architecture - and checks the service afterwards instead of
assuming it came up.

Molecule runs each role under Podman: a `default` scenario that converges the
real tasks, a `fail-fast-validation` scenario per failure case, and a `teardown`
scenario where the role has one. For what a container cannot prove,
`scripts/<role>/validate-deploy.sh` checks a real host from outside and
`validate-clean.sh` confirms a teardown left nothing behind.

CI is Woodpecker on Codeberg. `.woodpecker/lint.yaml` runs the linters on every
push; `.woodpecker/test.yaml` runs Molecule for `dns`, `automation`, `media`,
`honeypot`, `honeybench`, `gpu-qp`, `restic`, `supervisor`, `firewall`, `common`,
`os`, `hardware` and `prometheus-exporters`. A role joins that matrix once its
tests converge the real role rather than fixtures.

## Documentation

There is no docs site. Each role's `README.md` covers its variables and deploy steps, plus the recovery runbook where
the role owns state, and `CLAUDE.md` holds the standards every role follows.
`docs/` holds the role recipe and the testing, backup and monitoring write-ups; `docs/wip/` is
gitignored drafts.

---

<div align="center">

To the only God, be honour and glory for ever and ever.

</div>
