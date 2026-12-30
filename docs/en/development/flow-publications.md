---
title: Flow publications
description: Separate working drafts and published version numbers while preserving immutable call identities.
---

# Flow publications

The editor presents one working draft and numbered publications. Saving updates the visible working draft; publishing changed content advances the published version. Unsaved browser edits, saved unpublished changes and live publication are distinct states.

Internal source revisions remain immutable. Their IDs continue to identify API reads, selected publish requests, provider preparation and pinned calls. A separate publication ledger assigns user-facing version numbers and stores actual publication timestamps. This preserves recovery and API compatibility without presenting each save as a release.

We rejected overwriting revision rows: calls, prepared capabilities and integration authorizations already rely on immutable revision identity. We also rejected deriving publication history from every saved revision or its creation timestamp: saving is not publishing, and those dates do not prove publication.

Publishing rechecks the saved revision against current model requirements. The check refreshes model findings, preserves unrelated errors and leaves the saved source intact. A failed check leaves the published version and routes in place.

The publication transaction serializes version allocation with live-pointer and route updates. It compares the canonical Flow definition and the effective transcript sources. If both match, the live version, routes and publication timestamp stay the same. A successful response can therefore describe a requested draft revision newer than the live revision. Use the publication summary to identify the live version.

## Starting a call

The server selects a route, source revision and publication version together and checks them again when it stores a new call. If publication wins that race, the server can reject the stale attempt before admitting the call. For a retry, send the same request and idempotency key. A matching request that already succeeded returns the original call.

Joining or resuming a prepared call uses its stored plan. Calls created before version tracking retain their existing plans even when their original publication version is unknown.

## Caller transcript rollout

1. Apply the publication and call version migrations. Upgrade every process
   that reads, prepares, publishes or starts calls. Leave
   `VXPIPE_WRITE_CALLER_TRANSCRIPT_SOURCES` unset while older readers remain.
2. Verify each serving node can start a prepared call with stored transcript
   sources and each publishing node refuses a downgrade. Set
   `VXPIPE_WRITE_CALLER_TRANSCRIPT_SOURCES=true` consistently and restart the
   processes. The same choice governs draft validation, the Dialer, isolated
   previews, embedded compilation and trusted Gateway calls.
3. For an existing Live 3 Flow with a caller recognizer, test the saved draft.
   Existing publications keep their original caller source. Explicitly
   publish to change new calls. Repeating the publish keeps the version,
   routes and publication date.
4. To stop new writes, unset the variable and restart the processes. Keep
   the schema and readers that understand both formats. They can still
   serve an adopted publication. A writer using the old policy refuses
   changes that would downgrade it. Re-enable the setting before publishing
   changes to that Flow.

## History

Migration preserves the known current publication's existing number and date. Previously published revisions whose publication dates were overwritten cannot be reconstructed reliably; the initial history may therefore have fewer than three rows. Historical call references remain unchanged. Newly created flows publish as version 1; subsequent publications advance by one.

The UI uses `v6 Published` or `v6 · Unpublished changes`, and `Draft` before the first publication. The badge opens a reference-only history of at most three publications, plus the latest saved changes and save date if they differ from live. History contains no source, credentials or editing controls. Existing revision APIs remain the source-retrieval interface.

Implementation and verification evidence lives in the [milestone](https://github.com/HashNuke/notes/blob/main/vxpipe/milestones/call-spec-drafts-and-publications.md).
