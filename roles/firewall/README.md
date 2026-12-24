# firewall

Central UFW management for every Debian-family host: default policies, SSH access, the group's service ports and
per-host exceptions. `tasks/main.yml` is the whole role; `tasks/validate.yml` refuses input that would either open
SSH to the world or re-open it after it was restricted.

## Where it is applied

- The base play in `playbooks/site.yml` (`common` -> `firewall` -> `prometheus-exporters`) covers the whole `fleet`
  group.
- `dns`, `media`, `automation` and `gpu-qp` also include it, so `--tags <stack>` re-applies the rules on that host.
- The honeypot stays out: it runs firewalld on CentOS Stream.

## Inputs

| Variable | Meaning |
| --- | --- |
| `firewall_enabled` | Enable UFW at the end of the run (default `true`) |
| `firewall_policy_incoming` / `_outgoing` / `_routed` | Default policies, each `allow`, `deny` or `reject` |
| `firewall_logging` | `on`, `off`, `low`, `medium`, `high` or `full` |
| `firewall_ssh_sources` | Addresses/CIDRs allowed to reach `22`. Empty (default) keeps SSH open to every address |
| `firewall_common_ports` | Ports a whole **group** opens (`group_vars/services.yml`), entries `{port, proto?, comment?}` |
| `firewall_ports` | Ports this **host** opens, as plain port numbers |
| `firewall_rules` | Advanced rules: `{rule?, port?, proto?, src?, dest?, comment?}` |
| `firewall_docker_user_filter` | Also enforce the `src` of `firewall_rules` entries (tcp/udp, IPv4) on Docker-published ports on the primary interface. Appends a marked `DOCKER-USER` block to `/etc/ufw/after.rules` and reloads ufw on change. Docker hosts only; turning it off leaves the block until its marked lines are deleted by hand |
| `firewall_reset` | `ufw reset` before applying. Test-only, never set in production inventory |

## Rule order (why the file reads the way it does)

1. Policies, then logging.
2. SSH: the **source rules go in before the open rule is deleted**. A source UFW refuses therefore fails the run
   while SSH is still open, instead of locking the operator out.
3. Delete the open rule in both forms: UFW keeps `22` (any protocol) and `22/tcp` as separate rules.
4. `firewall_common_ports`, then `firewall_ports`, then `firewall_rules`.
5. With `firewall_docker_user_filter`: the `DOCKER-USER` block. Docker DNATs published ports through FORWARD, past
   ufw's INPUT rules, so the block returns established traffic, returns the listed source per port and drops every
   other new connection to that port (matched on the conntrack original destination port) arriving on the primary
   interface. Container egress, container-to-container traffic and ports without a `src` rule are untouched.
6. Enable UFW, then reload it when the block changed.

UFW is first-match, so a broad rule added earlier shadows a narrower one added later. That is why
`validate.yml` refuses `22` in `firewall_common_ports` or `firewall_ports` while `firewall_ssh_sources` is set:
step 4 runs after step 3, and a `22` entry there would silently restore the open rule on every run.

The whole rule block runs with `PATH` extended to `/usr/sbin`, because `ufw` lives there and non-login shells do not
carry it.

## Deployment

```bash
ansible-playbook -i inventory/production/hosts.yml playbooks/site.yml \
  --limit <host> --tags firewall --ask-vault-pass

# validation tasks only (this also runs the other roles' validation on that host)
ansible-playbook -i inventory/production/hosts.yml playbooks/site.yml \
  --limit <host> --tags validation --ask-vault-pass
```

## Tests

- `molecule/default` - the real role with SSH limited to a source: the source rule is in place before the open
  rules are deleted, a source ufw itself refuses fails the run while both open rules are still there, and the
  group ports, host ports and an advanced rule are read back from ufw's own rule files.
- `molecule/fail-fast-validation` - drives the real `validate.yml` once per refusal (policy values, logging
  value, `firewall_ssh_sources` shape, and the `22` collision on both port lists) and asserts each message.

A container cannot host netfilter: podman hands the network namespace to its own user namespace, which ufw
cannot write to. `prepare.yml` therefore stubs only the iptables binaries (`.config/molecule/shared/stub_iptables.yml`)
and ufw itself stays real. `ufw status numbered` on a host is still the only check of the kernel side; the staging
cycle in `docs/testing/beyond-molecule.md` covers it.
