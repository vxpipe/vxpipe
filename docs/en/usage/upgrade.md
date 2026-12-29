---
title: Upgrade VxPipe
description: Update an existing Railway or Docker installation to a newer VxPipe release.
sidebar:
  order: 4
---

## Railway

1. In Railway, open **VxPipe → Settings → Source**.
2. Change only the version after `ghcr.io/vxpipe/vxpipe:` to the [new release version](https://github.com/vxpipe/vxpipe/releases/latest).
3. Let active calls finish, then review and deploy the change.

## Docker

Follow [Upgrades and data](install/docker.md#upgrades-and-data) to back up
your database, run migrations and replace the containers.
