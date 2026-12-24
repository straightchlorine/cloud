# backup

Retired. This role is the teardown of the legacy backup coordinator and nothing else: `tasks/main.yml` does not
exist, so including `backup` as a role fails on purpose.

Use it through the playbook, which satisfies the gate:

```bash
ansible-playbook -i inventory/production/hosts.yml playbooks/backup-teardown.yml \
  --limit <host> -e backup_teardown_confirm=true --ask-vault-pass
```

It removes the coordinator's `backup-*`/`repository-*` units and unit files, both base trees (`/opt/backup`,
`/opt/enterprise-backup`), the backup account's sudo grant, the plain `/usr/local/bin/restic` copy (a symlink installed
by `roles/restic` is left alone) and the `fuse` `user_allow_other` line, then asserts nothing survives. The `backup`
account itself stays, locked and with a nologin shell. Hosts marked `teardown_protected: true` are refused by
`common/tasks/teardown_guard.yml`.

The playbook refuses to run as the `backup` account, because that is the account it removes the grant from: create the
connection user first (`playbooks/bootstrap.yml`) and set `ansible_user: ansible`.

Run it only after the replacement is proven: `/opt/backup` holds the legacy Storage Box key, so removing it before the
`supervisor-wyse` job has a good snapshot leaves no off-site copy. Once no host carries the coordinator, delete this
role together with `playbooks/backup-teardown.yml`.

## Tests

`molecule/teardown` lays out a fake coordinator (units, both trees, `backup-user` sudoers, plain restic copy,
fuse line), checks the unconfirmed refusal, runs the real teardown and verifies the removals, the kept
look-alikes (`dpkg-db-backup.service`, `ansible-backup` sudoers) and the stock `backup` account.
