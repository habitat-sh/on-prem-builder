+++
title = "Manage your SeaweedFS artifact store"

[menu]
  [menu.habitat]
    title = "SeaweedFS"
    identifier = "habitat/builder/on-prem/manage/seaweedfs"
    parent = "habitat/builder/on-prem/manage"
    weight = 20
+++

[SeaweedFS](https://min.io/) is an open source object storage server.
Chef Habitat On-Prem Builder uses SeaweedFS to store Habitat artifact (`.hart`) files.

## Habitat Builder data overview

Habitat Builder's data is lightweight, so backup and disaster recovery strategies are straightforward.
Builder has two types of data you should back up in case of a disaster:

- [Habitat package and user metadata stored with PostgreSQL](./postgres#back-up-the-postgresql-database).
- Habitat artifacts (`.hart`) files stored by SeaweedFS.

Chef Habitat On-Prem Builder supports only SeaweedFS artifact repositories.

Ideally you should run the entire On-Prem Builder cluster backup at the same time.
However, because Builder stores only metadata and artifacts, you have some flexibility in the timing of your backup operations.

## Backup Habitat artifacts stored by SeaweedFS

SeaweedFS stores its data on the filesystem in the default Builder configuration. A straightforward backup is to archive its data directory while the service is stopped. The default directory is `/hab/svc/builder-seaweedfs/data`.

Do not copy or archive SeaweedFS data files while the service is writing to them. Stop the Builder API service(s) to prevent new artifact requests, then stop SeaweedFS and create the archive. If the services run on different hosts, run each command on the host for that service:

```shell
hab svc stop habitat/builder-api
hab svc stop habitat/builder-seaweedfs
tar -czf /path/to/backup/seaweedfs-data-$(date +%F).tar.gz \
  -C /hab/svc/builder-seaweedfs data
```

Store the archive on backup storage separate from the SeaweedFS data directory. After the archive is complete, start SeaweedFS and then the API:

```shell
hab svc start habitat/builder-seaweedfs
hab svc start habitat/builder-api
```
