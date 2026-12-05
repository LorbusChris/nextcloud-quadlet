#!/usr/bin/env bash
#
# Database backup for the Nextcloud quadlet.
#
# Runs on the HOST, not inside a container. The obvious place for this would be
# the nextcloud image's /docker-entrypoint-hooks.d/pre-upgrade hook, which fires
# after the new image's files land but before `occ upgrade` touches the schema --
# but that image ships no database client at all (no mariadb-dump, no mysql), so
# a hook there cannot dump the database. mariadb-dump lives in the nextcloud-db
# image, so exec it there instead.
#
# podman-auto-update.service Requires= the unit that runs this, so a failed
# backup blocks the unattended upgrade rather than letting it proceed blind.
#
# Scope is deliberately narrow: database + config.php + the version file that
# says which release they belong to + custom_apps/. The apps in custom_apps/
# come from the app store, not the image, and an upgrade updates them: going
# back to an older release needs the versions that match the database. Not
# data/, and not html/, which the image restores.
#
# This is upgrade insurance, living on the same host and storage as the data
# it protects. It is NOT disaster recovery.

set -euo pipefail

# The dump holds password hashes and app tokens, config.php the instance
# secrets and the database password: keep everything this writes private.
umask 077

BACKUP_DIR="${BACKUP_DIR:-$HOME/storage/nextcloud/backup}"
NC_DIR="${NC_DIR:-$HOME/storage/nextcloud}"
DB_CONTAINER="${DB_CONTAINER:-nextcloud-db}"
DB_NAME="${DB_NAME:-nextcloud}"
KEEP="${KEEP:-10}"

stamp="$(date +%Y%m%d-%H%M%S)"
dest="$BACKUP_DIR/$stamp"

mkdir -p "$dest"

# Clean up a half-written backup rather than leaving something that looks
# restorable but is not.
cleanup_failed() {
    echo "backup failed; removing incomplete $dest" >&2
    rm -rf "${dest:?}"
}
trap cleanup_failed ERR

echo "==> dumping database '$DB_NAME' from container '$DB_CONTAINER'"
# The password is read from the container's own environment so it never appears
# in the host's process list. `sh -c '... "$1"' sh "$DB_NAME"` passes the db name
# as a positional arg instead of interpolating it into the shell string.
podman exec "$DB_CONTAINER" sh -c \
    'exec mariadb-dump --single-transaction --quick --default-character-set=utf8mb4 --user=root --password="$MYSQL_ROOT_PASSWORD" "$1"' \
    sh "$DB_NAME" \
    | gzip > "$dest/nextcloud-db.sql.gz"

echo "==> copying config.php"
install -m 0600 "$NC_DIR/config/config.php" "$dest/config.php"

# Records which Nextcloud release this dump belongs to, so a restore knows which
# image tag to roll back to.
if [[ -f "$NC_DIR/html/version.php" ]]; then
    install -m 0600 "$NC_DIR/html/version.php" "$dest/version.php"
fi

echo "==> archiving custom_apps"
tar -C "$NC_DIR" -czf "$dest/custom_apps.tar.gz" custom_apps

trap - ERR

echo "==> backup complete: $dest ($(du -sh "$dest" | cut -f1))"

# Retention. Timestamps sort lexically in chronological order, so plain sort is
# enough. Only whole directories written by a successful run are ever present.
while IFS= read -r stale; do
    [[ -n $stale ]] || continue
    echo "==> pruning old backup: $stale"
    rm -rf "${BACKUP_DIR:?}/${stale:?}"
done < <(
    find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' \
        | sort -r \
        | tail -n +$((KEEP + 1))
)
