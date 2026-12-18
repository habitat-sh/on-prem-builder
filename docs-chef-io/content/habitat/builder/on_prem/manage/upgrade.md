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
To upgrade the services, use the uninstall script to stop, unload, and remove them.

{{< note >}}

The uninstall script doesn't remove user data, so you can uninstall and reinstall the Habitat Builder services without losing data.

{{< /note >}}

## Before you begin

If you're upgrading to a Habitat Builder version dated **20260728** or later from an earlier version and you're using the bundled MinIO or PostgreSQL services, back up your `/hab/svc` directory and your `bldr.env` file prior to upgrading. Stop Builder and its storage services before backing up their data so that the PostgreSQL metadata and MinIO artifacts are consistent.

This release includes a migration from MinIO to SeaweedFS and a major version upgrade of PostgreSQL and upgrading to this release triggers an automatic data migration, which can take several minutes to complete.

If the upgrade fails, you can restore your backed-up data and roll back to an earlier Habitat Builder version.

If you store data on your own external PostgreSQL or S3-compliant storage, then you don't need to worry about upgrading the MinIO/SeaweedFS or PostgreSQL packages installed with Habitat Builder.

## Upgrade Chef Habitat On-Prem Builder

To upgrade Chef Habitat On-Prem Builder, follow these steps:

1. Clone a fresh copy of the [`habitat-sh/on-prem-builder`](https://github.com/habitat-sh/on-prem-builder) repository on the computer running Habitat On-Prem Builder.

1. Confirm your `bldr.env` file has a valid `HAB_AUTH_TOKEN` and set `BLDR_CHANNEL` to `on-prem-base`.

    See the [`bldr.env.sample`](https://github.com/habitat-sh/on-prem-builder/blob/main/bldr.env.sample) file for an example.

1. Uninstall all Habitat Builder services by running the [uninstall script](https://github.com/habitat-sh/on-prem-builder/blob/main/uninstall.sh):

    ```shell
    sudo ./uninstall.sh
    ```

1. After the services are uninstalled, reinstall them by running the [`install.sh` script](https://github.com/habitat-sh/on-prem-builder/blob/main/install.sh):

    ```shell
    ./install.sh
    ```

1. When migrating from MinIO to a new SeaweedFS installation, the script runs a migration before starting builder. Migration can take several minutes.

1. Optional: Follow the supervisor logs to monitor the Builder services, including a PostgreSQL migration when updating `builder-datastore`. Services may remain unavailable for a few minutes after `install.sh` completes.

    To follow the logs, run:

    ```shell
    journalctl -fu hab-sup
    ```

## Recover a failed MinIO migration

Keep the Builder API and proxy stopped on every frontend until migration succeeds.
For a single-node installation, run all commands on the same host. For separate-backend deployments, run the commands on the frontend or storage host as indicated.

To recover a failed migration, follow these steps:

1. On each frontend, stop the loaded services if they are running:

    ```shell
    sudo hab svc stop habitat/builder-api-proxy
    sudo hab svc stop habitat/builder-api
    ```

1. On the storage host, inspect the install-hook output and migration logs:

    ```shell
    sudo journalctl -u hab-sup --since "30 minutes ago" --no-pager
    sudo ls -la /hab/svc/builder-seaweedfs/var/migration
    sudo tail -n 80 /hab/svc/builder-seaweedfs/var/migration/minio.log
    sudo tail -n 80 /hab/svc/builder-seaweedfs/var/migration/seaweedfs.log
    ```

    The `failed` marker records a migration failure, and `in-progress.json` identifies an unfinished migration.
    Successful migration writes `complete.json` and `source-manifest.json`, then removes the failure and in-progress markers.
    Some errors occur before all these files are created; inspect the original installer output too.
    A successful service load or installer return alone doesn't establish that an asynchronously retried install hook has finished.

1. Fix the reported cause before retrying.

    Retain the original `/hab/svc/builder-minio/data`, its user configuration (normally `/hab/user/builder-minio/config/user.toml`), and the installed `core/minio` package.
    The hook needs an executable at `/hab/pkgs/core/minio/<version>/<release>/bin/minio`.
    It starts a temporary MinIO reader on loopback port 19001 and stops it afterward; the legacy MinIO service must remain stopped.
    Resolve any unrelated process occupying that port.
    Preserve SeaweedFS data and migration markers so the hook can resume the same migration.
    Don't change the source bucket or destination configuration during recovery.

1. On the storage host, stop SeaweedFS if it is running, then retry the failed package installation.
    Replace `VERSION/RELEASE` with the full package version and release shown in the failed installation output:

    ```shell
    sudo hab svc stop habitat/builder-seaweedfs
    sudo hab pkg install habitat/builder-seaweedfs/VERSION/RELEASE
    ```

    The explicit package installation runs the failed install hook in the foreground and waits for its result.
    If it fails again, leave the frontend stopped, inspect the new error, and retry after correcting it.
    Don't delete package-hook status files or migration markers to bypass a failure.

1. After the retry succeeds, confirm the completion marker on the storage host:

    ```shell
    sudo jq . /hab/svc/builder-seaweedfs/var/migration/complete.json
    sudo jq length /hab/svc/builder-seaweedfs/var/migration/source-manifest.json
    ```

    These markers are expected when legacy artifacts required migration; a fresh installation without legacy data doesn't need them.

1. On the storage host, start the loaded SeaweedFS service:

    ```shell
    sudo hab svc start habitat/builder-seaweedfs
    ```

1. After storage is ready, start the loaded API and proxy on each frontend:

    ```shell
    sudo hab svc start habitat/builder-api
    sudo hab svc start habitat/builder-api-proxy
    ```

    If installation stopped before a service was loaded, finish the normal installer for that host's role after the package retry succeeds.

1. Confirm the API is healthy, download existing artifacts, and upload and download a new artifact before allowing normal traffic.

Keep the original MinIO data for recovery; migration doesn't copy later SeaweedFS writes back to it.
Use the rollback procedures below if you need to return to MinIO instead of resuming migration.

## Roll back an upgrade

Choose the procedure that matches your situation:

- To return to the pre-**20260728** Builder release, roll back Builder and its data to `on-prem-stable`.
- To keep the newer Builder release on `on-prem-base` but return artifact storage to MinIO, roll back only the storage migration.

Both procedures require a consistent set of PostgreSQL metadata and MinIO artifacts.
The migration retains the original MinIO data, but it doesn't copy subsequent SeaweedFS changes back to MinIO. Returning to an earlier backup discards changes made since that backup. If Builder accepted writes after the migration, reconcile those changes or restore matching metadata and artifacts from a consistent backup before bringing Builder back online.

### Roll back Builder to on-prem-stable

Use this procedure to return to the pre-**20260728** Builder release after upgrading from it.
You need the pre-upgrade `/hab/svc` and `bldr.env` backups. The current installer provisions SeaweedFS even when `BLDR_CHANNEL` is set to `on-prem-stable`.

1. Uninstall all Habitat Builder services by running the [uninstall script](https://github.com/habitat-sh/on-prem-builder/blob/main/uninstall.sh):

    ```shell
    sudo ./uninstall.sh
    ```

1. Clone the `on-prem-stable` tag, which contains the installer that provisions MinIO:

    ```shell
    git clone --branch on-prem-stable --single-branch https://github.com/habitat-sh/on-prem-builder.git on-prem-stable
    cd on-prem-stable
    ```

1. Replace `/hab/svc` with the backed-up directory, preserving ownership and permissions. This restores both the earlier PostgreSQL data and MinIO artifacts.

1. Copy your backed-up `bldr.env` into the `on-prem-stable` directory:

    ```shell
    cp /path/to/backup/bldr.env ./bldr.env
    chmod 600 ./bldr.env
    ```

    Replace `/path/to/backup/bldr.env` with the path to your backup.

1. In `bldr.env`, set `BLDR_CHANNEL` to `on-prem-stable`.

1. Reinstall the services using the restored `bldr.env`:

    ```shell
    ./install.sh
    ```

1. Binlink Chef Habitat version 1.6:

    ```shell
    sudo hab pkg install core/hab --channel stable -bf
    ```

1. Restart the `hab-sup` systemd service:

    ```shell
    sudo systemctl restart hab-sup
    ```

### Roll back SeaweedFS to MinIO

Use this procedure to keep the newer Builder services on `on-prem-base` while returning to the original bundled MinIO artifact store.
This procedure doesn't downgrade PostgreSQL or require the pre-upgrade PostgreSQL backup.
If PostgreSQL metadata changed after the migration, preserve consistency with the MinIO artifacts as described above; don't restore an older PostgreSQL data directory into a newer PostgreSQL version.
The steps assume the newer Builder services were installed and loaded before the rollback.

1. Stop the Builder API wherever it's running to prevent artifact writes:

    ```shell
    sudo hab svc stop habitat/builder-api
    ```

1. On the storage node, unload SeaweedFS:

    ```shell
    sudo hab svc unload habitat/builder-seaweedfs
    ```

1. On the storage node, use the original `/hab/svc/builder-minio/data` and `/hab/user/builder-minio/config/user.toml`. The migration would not have deleted either of these. So the original data and configuration should still be in place. If the original configuration used `/hab/svc/builder-minio/user.toml`, restore it to `/hab/user/builder-minio/config/user.toml`. Keep SeaweedFS data until you've verified the rollback.

1. Start the legacy MinIO service.
   The MinIO package must still be available in the pre-migration channel:

    ```shell
    sudo hab svc load habitat/builder-minio --channel on-prem-base
    ```

1. On each frontend node, ensure the `[s3]` settings in `/hab/user/builder-api/config/user.toml` point to the MinIO endpoint and use its original bucket and credentials. The newer API's `seaweedfs` backend supports S3-compatible endpoints, including MinIO. Keep `BLDR_CHANNEL=on-prem-base` in `bldr.env`.

1. Verify MinIO is running and accessible from each frontend, then restart the Builder API:

    ```shell
    sudo hab svc start habitat/builder-api
    ```

1. Verify that existing artifacts can be downloaded and that a new artifact can be uploaded. Don't rerun the current `install.sh` unchanged: it provisions SeaweedFS again and overwrites the API storage configuration.
