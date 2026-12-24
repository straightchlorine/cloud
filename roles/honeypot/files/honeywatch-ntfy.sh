#!/usr/bin/env bash
# Posts one message to the operator's ntfy topic. Shared by the failure handler
# (honeywatch-notify@.service) and the success paths of the backup and mmdb
# refresh scripts.
#
# Usage: honeywatch-ntfy TITLE TAGS MESSAGE [PRIORITY]
# Env (from /etc/honeywatch/notify.env): NTFY_URL, optional NTFY_TOKEN.
#
# It exits 0 even when curl fails, and does nothing without NTFY_URL.
# Notifications are best-effort, and a broken ntfy must never turn a good job into
# a failed unit or cascade through OnFailure.

set -u

[ -n "${NTFY_URL:-}" ] || exit 0

# The token goes through stdin (curl -K -), never argv, which every uid can read in /proc.
set -- --silent --fail --max-time 10 \
    -H "Title: $1" \
    -H "Tags: $2" \
    ${4:+-H "Priority: $4"} \
    -d "$3" \
    "$NTFY_URL"
if [ -n "${NTFY_TOKEN:-}" ]; then
    printf 'header = "Authorization: Bearer %s"\n' "$NTFY_TOKEN" | curl -K - "$@" >/dev/null 2>&1 || true
else
    curl "$@" >/dev/null 2>&1 || true
fi
