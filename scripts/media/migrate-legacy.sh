#!/usr/bin/env bash
# Export and restore the beets DB, Navidrome DB, secrets and download archive between two host layouts.
# Run it on the Pi as the stack user, because it uses sudo.
# The SSD survives an SD card wipe, so the export directory on it is safe.
#
#   1. old layout: migrate-legacy.sh export  (writes /mnt/data/migration; copy it off-Pi too)
#   2. new layout: deploy with -e common_start_stack=false so Navidrome never starts,
#                  then migrate-legacy.sh restore
#                  (refuses a non-empty library.db, archive or navidrome.db; --force overwrites)
#   3. redeploy normally
#
# Env overrides: LIB (/mnt/data), OLD_STACK (~/music-stack or ~/stack), STACK (~/stack).
set -euo pipefail

LIB="${LIB:-/mnt/data}"
# The old layout keeps its stack home at ~/music-stack, while the role uses ~/stack.
# The default picks whichever exists, so `export` works on either.
OLD_STACK="${OLD_STACK:-$([ -d "$HOME/music-stack" ] && echo "$HOME/music-stack" || echo "$HOME/stack")}"
STACK="${STACK:-$HOME/stack}"
MIG="$LIB/migration"
FORCE=0
[ "${2:-}" != --force ] || FORCE=1

export_legacy() {
    command -v sqlite3 >/dev/null || sudo apt-get install -y sqlite3
    # The library root is root-owned because it is a mount point.
    # The export directory is created with our own ownership so the copies below need no sudo.
    sudo install -d -o "$(id -un)" -g "$(id -gn)" "$MIG"

    # The old layout keeps beets under the stack home and the download archive at the data root.
    # The role's layout keeps them in $LIB/beets and $LIB/state.
    local beet_db="" archive="" path
    for path in "$OLD_STACK/config/beets/library.db" "$LIB/beets/library.db"; do
        if [ -f "$path" ]; then beet_db="$path"; break; fi
    done
    [ -n "$beet_db" ] || {
        echo "no beets library.db (looked in $OLD_STACK/config/beets, $LIB/beets)" >&2
        exit 1
    }
    for path in "$LIB/state/youtube-archive.txt" "$LIB/youtube-archive.txt"; do
        if [ -f "$path" ]; then archive="$path"; break; fi
    done

    # The sqlite .backup command gives a consistent copy while Navidrome is running.
    sudo sqlite3 -cmd '.timeout 10000' "$LIB/navidrome-data/navidrome.db" ".backup '$MIG/navidrome.db'"
    sqlite3 "$beet_db" ".backup '$MIG/beets-library.db'"

    if [ -n "$archive" ]; then
        cp "$archive" "$MIG/youtube-archive.txt"
    else
        echo "warning: no youtube-archive.txt found - the next sync would re-download everything" >&2
    fi

    # The role persists the secret as a file, while the old layout kept it only in .env.
    if [ -f "$OLD_STACK/.navidrome_jwt_secret" ]; then
        install -m 0600 "$OLD_STACK/.navidrome_jwt_secret" "$MIG/navidrome_jwt_secret"
    else
        grep '^NAVIDROME_JWT_SECRET=' "$OLD_STACK/.env" | cut -d= -f2- | tr -d '"' > "$MIG/navidrome_jwt_secret"
    fi

    sudo chown -R "$(id -un):" "$MIG"
    chmod 600 "$MIG/navidrome_jwt_secret"

    for f in navidrome.db beets-library.db; do
        [ "$(sqlite3 "$MIG/$f" 'PRAGMA integrity_check')" = ok ] || { echo "integrity check failed: $f" >&2; exit 1; }
    done
    [ -s "$MIG/navidrome_jwt_secret" ] || { echo "no Navidrome JWT secret found in $OLD_STACK" >&2; exit 1; }
    echo "Exported $beet_db / $archive to $MIG:"
    ls -la "$MIG"
    echo "Tracks in the Navidrome DB: $(sqlite3 "$MIG/navidrome.db" 'select count(*) from media_file')"
    echo "Items in the beets DB:      $(sqlite3 "$MIG/beets-library.db" 'select count(*) from items')"
    if [ -f "$MIG/youtube-archive.txt" ]; then
        echo "Archive entries:            $(wc -l < "$MIG/youtube-archive.txt")"
    else
        echo "Archive entries:            (none found)"
    fi
}

restore_legacy() {
    for f in navidrome.db beets-library.db youtube-archive.txt navidrome_jwt_secret; do
        [ -f "$MIG/$f" ] || { echo "$MIG/$f missing - run export on the old Pi first" >&2; exit 1; }
    done
    [ -d "$LIB/navidrome-data" ] && [ -d "$LIB/beets" ] && [ -d "$LIB/state" ] && [ -d "$STACK" ] \
        || { echo "role layout missing - deploy with -e common_start_stack=false first" >&2; exit 1; }
    if docker ps --format '{{.Names}}' | grep -qx navidrome; then
        echo "navidrome is running - restore needs it never started (common_start_stack=false)" >&2
        exit 1
    fi

    local f
    for f in "$LIB/beets/library.db" "$LIB/state/youtube-archive.txt" "$LIB/navidrome-data/navidrome.db"; do
        [ "$FORCE" = 1 ] || [ ! -s "$f" ] || { echo "$f is not empty - restore would overwrite it; use restore --force" >&2; exit 1; }
    done

    # Navidrome runs as the stack uid inside the userns-remapped container, so the files need the remapped owner.
    local remap_uid remap_gid
    remap_uid="$(awk -F: '/^dockremap:/{print $2}' /etc/subuid)"
    remap_gid="$(awk -F: '/^dockremap:/{print $2}' /etc/subgid)"
    [ -n "$remap_uid" ] || { echo "no dockremap range - is userns-remap active?" >&2; exit 1; }

    sudo rm -f "$LIB"/navidrome-data/navidrome.db*
    sudo install -o "$((remap_uid + $(id -u)))" -g "$((remap_gid + $(id -g)))" -m 0644 \
        "$MIG/navidrome.db" "$LIB/navidrome-data/navidrome.db"
    install -m 0644 "$MIG/beets-library.db" "$LIB/beets/library.db"
    install -m 0644 "$MIG/youtube-archive.txt" "$LIB/state/youtube-archive.txt"
    # The next deploy reads this file into .env, so existing logins stay valid.
    install -m 0600 "$MIG/navidrome_jwt_secret" "$STACK/.navidrome_jwt_secret"

    cat <<EOF
Restored. Next:
  1. Redeploy normally (without common_start_stack=false).
  2. ./scripts/media/validate-deploy.sh <host>, and check plays/stars/playlists in Navidrome.
  3. Optional: media-sync --adopt, then media-sync --backfill (lyrics + ReplayGain).
  4. Once satisfied: sudo rm -rf $MIG (the nightly snapshot covers this state).
EOF
}

case "${1:-}" in
    export) export_legacy ;;
    restore) restore_legacy ;;
    *) echo "usage: migrate-legacy.sh export|restore [--force]"; exit 2 ;;
esac
