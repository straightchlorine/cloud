# prometheus-exporters

Monitoring side of every fleet host: a pinned Node Exporter, a Pi hardware textfile collector, and - on the DNS
host only - the Pi-hole exporter. Ports are opened only for the Prometheus server, and the run fails when an enabled
exporter does not answer.

Docker container metrics are **not** here: they come from cAdvisor, deployed by `roles/common`. There is no NVIDIA
exporter in this role.

## What it installs

| Piece | Where | Notes |
| --- | --- | --- |
| Node Exporter | `/opt/prometheus-exporters` | Binary release, SHA256 verified against the release's `sha256sums.txt`; the distribution package is stopped and purged first, because it holds the port and the account |
| Pi hardware metrics | textfile collector | `pi_hardware_metrics.sh` as its own unit, writing `pi_hardware.prom`; ARM-only (skipped elsewhere) |
| Pi-hole exporter | `/opt/prometheus-exporters/bin` | Opt-in; its release ships one `linux-arm` binary for every ARM architecture, so the download suffix is chosen separately |

The role also refuses to continue when a process of the exporters account belongs to a unit it did not install, so a
leftover exporter cannot share the account or the port.

## Inputs

| Variable | Meaning |
| --- | --- |
| `prometheus_exporters_enabled` | Master switch for the role |
| `prometheus_exporters_node_exporter_enabled` | Node Exporter (default `true`) |
| `prometheus_exporters_node_exporter_version` / `_port` | Pinned release and listen port (`1.12.1`, `9100`) |
| `prometheus_exporters_node_exporter_install_method` | `binary` (default, pinned + checksummed) or `package` |
| `prometheus_exporters_node_exporter_enabled_collectors` | Collector allow-list |
| `prometheus_exporters_node_exporter_textfile_dir` | Where the textfile collector reads from |
| `prometheus_exporters_pi_hardware_metrics_enabled` / `_interval` | Pi hardware series (default on, 60 s) |
| `prometheus_exporters_pihole_exporter_enabled` | Pi-hole exporter, DNS hosts only (default `false`) |
| `prometheus_exporters_pihole_exporter_version` / `_port` | Pinned release and port (`v1.2.0`, `9617`) |
| `prometheus_exporters_pihole_exporter_target_host` | Required when the exporter is enabled; no default |
| `prometheus_exporters_ufw_enabled` | Open the exporter ports (default `true`) |
| `prometheus_exporters_firewall_source` | **Required** when UFW is enabled: the only address allowed to scrape. Set per host group in `group_vars/prometheus.yml` |
| `prometheus_exporters_health_check_enabled` / `_timeout` | Post-deploy checks (default on, 30 s) |

Each monitored host also sets the service-discovery labels `prometheus_environment` (group var), `prometheus_role`
and `device_type` (host_vars); `validate.yml` requires all three.

## Validation and health

`validate.yml` runs through `common/tasks/unified_validation.yml`, then checks the exporter ports, the Pi-hole target
when enabled, and that `prometheus_exporters_firewall_source` is defined whenever UFW is on.

`health_checks.yml` probes the Node Exporter on `primary_ip` (it does not listen on localhost), the Pi-hole exporter on
`127.0.0.1`, and the freshness of `pi_hardware.prom`, then prints a report. The run **fails** when the Node Exporter is
not answering; the Pi-hole exporter is reported but not fatal.

## Deployment

```bash
ansible-playbook -i inventory/production/hosts.yml playbooks/site.yml \
  --limit <host> --ask-vault-pass

# validation only
ansible-playbook -i inventory/production/hosts.yml playbooks/site.yml \
  --limit <host> --tags validation --ask-vault-pass
```

`playbooks/dns-teardown.yml` calls `tasks_from: pihole_exporter_teardown`, which removes only the Pi-hole exporter's
artifacts and its source-scoped rule; the shared `prometheus` account stays for the other exporters.

## Tests

- `molecule/default` - real `common_setup.yml`, the hardware collector run as its unit runs it, and the pihole
  exporter teardown with its gate satisfied.
- `molecule/fail-fast-validation` - one case per refusal, each asserting its own message.
- `molecule/pihole-exporter` - the exporter unit's lifecycle against a stub binary; the real download needs a host
  with Pi-hole.
