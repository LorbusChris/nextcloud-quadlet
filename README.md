# Nextcloud Quadlet

Run containerized Nextcloud as systemd services with Podman 5.

## Setup

Clone this repo and enter the directory.
Next, create an `inventory.yml` with the following variables:

```yaml
all:
  hosts:
    #127.0.0.1:
    #  ansible_connection: local
    #  ansible_user: myuser
    192.168.100.42:
      ansible_connection: ssh
      ansible_user: myuser
      ansible_ssh_private_key_file: ~/.ssh/my.key
  vars:
    nc_admin_password: "MYSUPERSECRETNCADMINPW"
    nc_trusted_domains: "cloud.example.com"
    nc_trusted_proxies: ""
    nc_default_language: "de"
    nc_default_phone_region: "DE"
    nc_default_locale: "de_DE"
    nc_default_timezone: "Europe/Berlin"
    #nc_loglevel: 2
    #nc_storage_dir: "/var/mnt/storage/nextcloud"
    ansible_become_password: "MYSUDOPW"

```

Most of these settings are applied once, when Nextcloud is installed.
`nc_loglevel` (0 debug, 1 info, 2 warning, 3 error, 4 fatal; default 2) is
applied every time the pod starts, so a level raised by hand for debugging
goes back on the next start.

All data and configuration live under `nc_storage_dir`, which defaults to
`~/storage/nextcloud`. It must be an absolute path the user can write to; the
playbook creates it. The files under `.config/` are templates that the playbook
renders with this path.

Note: The Ansible Playbook expects the TLS certs for use with Nextcloud's Envoy proxy to already
be present at `<nc_storage_dir>/certs/certificate.{key,pem}` on the target machine.

Envoy reloads the certificate when a file is moved into `certs/`, not when
the files are written over in place. To replace them, write the new files
next to the old ones and move them into place, the certificate first; keep
the key readable only by the user:

```bash
install -m 0644 new.pem <nc_storage_dir>/certs/.certificate.pem
mv -f <nc_storage_dir>/certs/.certificate.pem <nc_storage_dir>/certs/certificate.pem
install -m 0600 new.key <nc_storage_dir>/certs/.certificate.key
mv -f <nc_storage_dir>/certs/.certificate.key <nc_storage_dir>/certs/certificate.key
```

In between, Envoy logs one "Failed to reload certificates" warning: the new
certificate doesn't match the old key yet. It loads both once the key is in
place.

Run the playbook with `ansible-playbook playbook.yml`.

Go to `cloud.example.com:8000`.

## What runs

Two pods on the `nextcloud` podman network:

- `nextcloud`: the Nextcloud server, Collabora Office (`nextcloud-office`) and
  Envoy, which terminates TLS on port 8000 (Nextcloud) and 9000 (Collabora).
- `nextcloud-database`: MariaDB and Valkey. Neither publishes a port on the
  host; Nextcloud reaches them by name over the podman network.

The Nextcloud server has the fixed address `192.168.27.10`, which Collabora's
settings name. The network hands out other addresses only from
`192.168.27.128/25`, so no other container can take it. A network created
before that range was added keeps its old settings; recreate it once, with
both pods stopped:

```bash
systemctl --user stop nextcloud-cron.timer nextcloud-pod.service nextcloud-database-pod.service
podman network rm nextcloud
systemctl --user start nextcloud-database-pod.service nextcloud-pod.service nextcloud-cron.timer
```

`nextcloud-cron.timer` runs Nextcloud's background jobs every 5 minutes.

## Updates

`podman-auto-update.timer` pulls new images for every container with
`AutoUpdate=registry`. The Nextcloud image's entrypoint then upgrades
Nextcloud when the server container starts. `nextcloud-cron` does not start
upgrades itself; it skips its run while an upgrade or maintenance mode is
under way.

A drop-in makes `podman-auto-update.service` require `nextcloud-backup.service`:
if the database backup fails, no image is updated. This applies to every
container of the user that has `AutoUpdate=registry`.

`lifecycle.sh upgrade` is for a deliberate upgrade by hand. Never run it while
the server container is starting on a new image.

## Backups

`nextcloud-backup.service` (`bin/backup.sh`) dumps the database with
`mariadb-dump --single-transaction`, copies `config.php` and `version.php`,
archives `custom_apps/`, and writes all of it to
`<nc_storage_dir>/backup/<timestamp>/`, readable only by the user. It keeps the
newest 10 (`KEEP`). It runs nightly at 04:30 (`nextcloud-backup.timer`) and
before every automatic update. The `custom_apps/` archive is the largest part,
about 250 MB with the apps `lifecycle.sh init` installs.

Back up `nc_storage_dir` off the host, `backup/` included. Back up the
podman secrets too (`~/.local/share/containers/storage/secrets`): they hold the
database passwords, and a fresh deployment would generate new ones that the
existing database rejects.

To restore a backup, stop Nextcloud and restore the dump into an empty
database. The dump drops and recreates only the tables it contains: restored
into the database of a newer release, the tables that release added stay
behind, and the next `occ upgrade` fails on them.

```bash
systemctl --user stop nextcloud-cron.timer nextcloud-pod.service
podman exec nextcloud-db sh -c 'exec mariadb --user=root --password="$MYSQL_ROOT_PASSWORD" \
  -e "DROP DATABASE nextcloud; CREATE DATABASE nextcloud"'
gunzip -c <nc_storage_dir>/backup/<timestamp>/nextcloud-db.sql.gz \
  | podman exec -i nextcloud-db sh -c 'exec mariadb --user=root --password="$MYSQL_ROOT_PASSWORD" nextcloud'
cp <nc_storage_dir>/backup/<timestamp>/config.php <nc_storage_dir>/config/config.php
systemctl --user start nextcloud-pod.service nextcloud-cron.timer
podman exec -u www-data nextcloud-server php occ upgrade
podman exec -u www-data nextcloud-server php occ maintenance:update:htaccess
podman exec -u www-data nextcloud-server php occ maintenance:data-fingerprint
```

`occ upgrade` brings a backup from an older release up to the running one,
and does nothing on the same release. `maintenance:data-fingerprint` tells the
desktop and mobile clients that the server's state went back, so they don't
treat their newer local files as deleted on the server.

To go back to the release the backup came from instead (the backup's
`version.php` names it), do this before starting the pod:

```bash
# set Image= in nextcloud-server.container, nextcloud-init.container and
# nextcloud-cron.container to that release, e.g. docker.io/nextcloud:34-apache
systemctl --user daemon-reload
rm <nc_storage_dir>/html/version.php
rm -rf <nc_storage_dir>/custom_apps
tar -C <nc_storage_dir> -xzf <nc_storage_dir>/backup/<timestamp>/custom_apps.tar.gz
```

The server's entrypoint refuses to start an image older than the code in
`html/`; without `version.php` it replaces that code with the image's. That
code's `.htaccess` lacks the rules for short URLs such as `/login`;
`occ maintenance:update:htaccess` in the block above adds them. The newer
release also updated the apps in `custom_apps/`, to versions the older one
disables as incompatible. The archive brings back the versions that match the
database.
