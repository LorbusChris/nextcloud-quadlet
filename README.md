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
    #nc_storage_dir: "/var/mnt/storage/nextcloud"
    ansible_become_password: "MYSUDOPW"

```

All data and configuration live under `nc_storage_dir`, which defaults to
`~/storage/nextcloud`. It must be an absolute path the user can write to; the
playbook creates it. The files under `.config/` are templates that the playbook
renders with this path.

Note: The Ansible Playbook expects the TLS certs for use with Nextcloud's Envoy proxy to already
be present at `<nc_storage_dir>/certs/certificate.{key,pem}` on the target machine.

Run the playbook with `ansible-playbook playbook.yml`.

Go to `cloud.example.com:8000`.

## What runs

Two pods on the `nextcloud` podman network:

- `nextcloud`: the Nextcloud server, Collabora Office (`nextcloud-office`) and
  Envoy, which terminates TLS on port 8000 (Nextcloud) and 9000 (Collabora).
- `nextcloud-database`: MariaDB and Valkey. Neither publishes a port on the
  host; Nextcloud reaches them by name over the podman network.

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

To restore a dump into the running database:

```bash
gunzip -c <nc_storage_dir>/backup/<timestamp>/nextcloud-db.sql.gz \
  | podman exec -i nextcloud-db sh -c 'exec mariadb --user=root --password="$MYSQL_ROOT_PASSWORD" nextcloud'
```
