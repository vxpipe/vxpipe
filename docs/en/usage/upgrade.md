---
title: Upgrade VxPipe
description: Update an existing Railway or Docker installation to a newer VxPipe release.
sidebar:
  order: 4
---

## Upgrading from a version before 0.9.0-rc.4

The 0.9.0-rc.4 migration adds an index to `usage_amounts`. PostgreSQL pauses
writes to this table while it builds the index. Let active calls finish and
pause new calls until the migration completes. For a large usage history,
plan a maintenance window.

## Railway

1. In Railway, open **VxPipe → Settings → Source**.
2. Change only the version after `ghcr.io/vxpipe/vxpipe:` to the [new release version](https://github.com/vxpipe/vxpipe/releases/latest).
3. Let active calls finish, then review and deploy the change.

## Docker

Follow [Upgrades and data](install/docker.md#upgrades-and-data) to back up
your database, run migrations and replace the containers.
