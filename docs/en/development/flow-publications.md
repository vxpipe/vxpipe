---
title: Flow publications
description: Separate working drafts and published version numbers while preserving immutable call identities.
---

# Flow publications

The editor presents one working draft and numbered publications. Saving updates the visible working draft; publishing changed content advances the published version. Unsaved browser edits, saved unpublished changes and live publication are distinct states.

Internal source revisions remain immutable. Their IDs continue to identify API reads, selected publish requests, provider preparation and pinned calls. A separate publication ledger assigns user-facing version numbers and stores actual publication timestamps. This preserves recovery and API compatibility without presenting each save as a release.

We rejected overwriting revision rows: calls, prepared capabilities and integration authorizations already rely on immutable revision identity. We also rejected deriving publication history from every saved revision or its creation timestamp: saving is not publishing, and those dates do not prove publication.

Publishing rechecks the saved revision against current model requirements. The check refreshes model findings, preserves unrelated errors and leaves the saved source intact. A failed check leaves the published version and routes in place.

If `mix vxpipe.flow.publish` fails with `flow_not_publishable`, read the
`validation_errors` JSON that follows the code. Each issue includes the
field path and a reason. Correct the draft before publishing again.

The publication transaction serializes version allocation with live-pointer and route updates. It compares the canonical Flow definition and the effective transcript sources. If both match, the live version, routes and publication timestamp stay the same. A successful response can therefore describe a requested draft revision newer than the live revision. Use the publication summary to identify the live version.

## Starting a call

The server selects a route, source revision and publication version together and checks them again when it stores a new call. If publication wins that race, the server can reject the stale attempt before admitting the call. For a retry, send the same request and idempotency key. A matching request that already succeeded returns the original call.

Joining or resuming a prepared call uses its stored plan. Calls created before version tracking retain their existing plans even when their original publication version is unknown.

## Caller transcripts

New drafts and publications use the chosen caller speech-to-text model automatically.
A private call in the Dialer uses the saved draft’s selection. It leaves the
live Flow unchanged. For example, an older Live 3 publication can still use
Fish caller text even though the draft uses a separate speech-to-text model.

Publish to switch new calls. If the effective source changes, publishing
advances the version once even when the saved definition is identical.
Existing calls keep the source they started with. An older writer cannot
replace a publication that already records its transcript choices.

Embedded calls and trusted Gateway calls use the selection as soon as
they compile. On an existing installation, migrate the database and stop
older processes before starting new publishers. Every serving process
must be able to read transcript choices before the first new publication.
Keep serving and publishing processes on the same draft policy. Retain
compatible readers if you roll back.

## Agent transcripts

Once a Flow has a publication that uses a separate speech-to-text model
for agent audio, only a publisher that supports that choice can publish
another version. This also applies after switching back to built-in
transcripts. Other Flows can still be published independently.

Compatible publishers set a marker on each new publication. The migration
defaults that marker to false for earlier publishers. PostgreSQL rejects
their inserts for protected Flows
and refuses to remove the guard while any published version uses
separate agent speech-to-text. Keep the migration in place if you
roll back the application. Use a compatible reader for existing calls.

## History

Migration preserves the known current publication's existing number and date. Previously published revisions whose publication dates were overwritten cannot be reconstructed reliably; the initial history may therefore have fewer than three rows. Historical call references remain unchanged. Newly created flows publish as version 1; subsequent publications advance by one.

The UI uses `v6 Published` or `v6 · Unpublished changes`, and `Draft` before the first publication. The badge opens a reference-only history of at most three publications, plus the latest saved changes and save date if they differ from live. History contains no source, credentials or editing controls. Existing revision APIs remain the source-retrieval interface.

Implementation and verification evidence lives in the [milestone](https://github.com/HashNuke/notes/blob/main/vxpipe/milestones/call-spec-drafts-and-publications.md).
