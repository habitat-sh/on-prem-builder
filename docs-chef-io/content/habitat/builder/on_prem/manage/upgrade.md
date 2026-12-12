+++
title = "Upgrade your Chef Habitat On-Prem Builder deployment"

[menu]
  [menu.habitat]
    title = "Upgrade Builder"
    identifier = "habitat/builder/on-prem/manage/upgrade"
    parent = "habitat/builder/on-prem/manage"
    weight = 50
+++

Chef Habitat On-Prem Builder services don't upgrade automatically.
To upgrade, stop and uninstall the services, then reinstall them using the updated
on-prem Builder scripts. Local artifact storage now uses SeaweedFS.

{{< note >}}

The uninstall script preserves service data and user configuration. When upgrading
from MinIO, retain `/hab/svc/builder-minio/data`, the existing MinIO `user.toml`,
and the installed `core/minio` package. The SeaweedFS install hook uses them to
migrate artifacts automatically.

{{< /note >}}

## Before you begin

Back up `/hab/svc`, `/hab/user`, and your `bldr.env` before upgrading. Keep clients
and all frontend nodes offline until artifact and database migrations complete.
Allow downtime and enough free space for the SeaweedFS copy plus two temporary
copies of the largest artifact.

Update `bldr.env` using the current `bldr.env.sample`. Replace the old
`MINIO_ENDPOINT`, `MINIO_BUCKET`, `MINIO_ACCESS_KEY`, and `MINIO_SECRET_KEY`
settings with `SEAWEEDFS_ENDPOINT`, `SEAWEEDFS_BUCKET_NAME`,
`SEAWEEDFS_ACCESS_KEY`, and `SEAWEEDFS_SECRET_KEY`. Local SeaweedFS uses
`http://localhost:9000`. Remote frontend nodes must use the storage host's
reachable address. Replacing these environment variables does not change the
retained MinIO user configuration.

The SeaweedFS install hook discovers the source bucket from the old MinIO
`user.toml`, starts the retained `core/minio` binary temporarily, copies and
verifies artifacts, and stops its temporary processes. It skips completed or
unnecessary migrations. PostgreSQL upgrades can also trigger a data migration.

Deployments using external S3-compatible storage or Artifactory keep using their
configured storage service; the installer does not provision local SeaweedFS for
them. External PostgreSQL deployments also skip the local datastore upgrade.

## Upgrade Chef Habitat On-Prem Builder

1. Clone a fresh copy of the [`habitat-sh/on-prem-builder`](https://github.com/habitat-sh/on-prem-builder)
   repository on the computer running Builder.

1. Update your `bldr.env` with the SeaweedFS settings from
   [`bldr.env.sample`](https://github.com/habitat-sh/on-prem-builder/blob/main/bldr.env.sample).
   Confirm that `HAB_AUTH_TOKEN` is valid and select the release channel with
   `BLDR_CHANNEL`. The selected channel must contain the updated Builder packages;
   `BLDR_SEAWEEDFS_CHANNEL` can override the storage package's channel.

1. Stop all frontend nodes, then uninstall the Builder services on the storage host:

    ```shell
    sudo ./uninstall.sh
    ```

1. Reinstall the services:

    ```shell
    ./install.sh
    ```

    For a storage-only host, use `./install.sh --install-seaweedfs`.
    `--install-minio` remains an alias for that option.

1. Monitor the Supervisor and install-hook logs while migrations run:

    ```shell
    journalctl -fu hab-sup
    ```

    SeaweedFS migration logs are under
    `/hab/svc/builder-seaweedfs/logs/` and
    `/hab/svc/builder-seaweedfs/var/migration/`. A successful artifact migration
    reports a message such as:

    ```text
    Migration complete: 123 artifacts verified. Original MinIO data retained.
    ```

    For a migrated deployment, retain `var/migration/complete.json` and the source
    manifest. If migration fails, inspect the install-hook, `minio.log`, and
    `seaweedfs.log` output, correct the problem, and retry the failed package
    installation. Init does not perform migration, and Habitat skips previously
    successful install hooks for the same package release.

1. Confirm the services are healthy and download existing artifacts through
   Builder before restoring client traffic. For split deployments, upgrade the
   storage host before bringing the frontend nodes back online.

## Roll back an upgrade

1. Keep clients offline and uninstall the Builder services:

    ```shell
    sudo ./uninstall.sh
    ```

1. Restore the backed-up `/hab/svc`, `/hab/user`, and `bldr.env`. Account for any
   artifacts uploaded after the upgrade; the retained MinIO data is the snapshot
   from migration time.

1. Check out the previous on-prem scripts and select the previous package channel
   in `bldr.env`. A rollback to a MinIO-based release requires its matching scripts,
   MinIO configuration variables, packages, and a compatible Habitat CLI/Supervisor.

1. Reinstall and restart the Supervisor:

    ```shell
    ./install.sh
    sudo systemctl restart hab-sup
    ```

1. Verify the services and artifact downloads before restoring traffic.
