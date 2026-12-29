export const attemptId = "22222222-2222-4222-8222-222222222222";
export const runId = "11111111-1111-4111-8111-111111111111";
export const tabId = "33333333-3333-4333-8333-333333333333";
export const saved = { flowId: "123", revision: 3, publishedRevision: null };
export const now = "2026-01-01T04:30:00Z";
export const preparation = {
  request_id: attemptId, media_confirmed: false, binding: "x".repeat(43), run_id: null, caller_number: null, state: "prepared", reason: null,
  server_time: now, revision: 3, prepared_until: "2026-01-01T04:31:30Z", expires_at: "2026-01-01T04:31:30Z",
  lease_until: null, created_at: null, max_duration_ms: 360_000,
};
export const started = {
  ...preparation, state: "starting", binding: null, run_id: runId, created_at: now,
  expires_at: "2026-01-01T05:30:00Z", lease_until: "2026-01-01T04:30:45Z",
};
export const connected = { ...started, media_confirmed: true, state: "active", media: "connected", activation_id: "menu-a", ready: false };
export const observation = {
  cursor: 1, revision: 1, run_id: runId, server_time: now, expires_at: started.expires_at,
  latest_fact_sequence: 1, latest_variable_revision: 0, dropped: 0, rejected: 0,
  snapshot: {
    schema_version: 1, usage_incomplete: false, audio_quality_unavailable: true,
    call: { id: runId, revision: 3, state: "running", created_at: now, started_at: now, ended_at: null, terminal_reason: null, duration_ms: null },
    incarnation: { room_id: "room", incarnation_id: "incarnation" },
    participants: [], timeline: [], metrics: [], metrics_availability: {state: "available"},
    variables: {state: "unavailable", reason: "not-captured"},
    completeness: { state: "complete", missing_sequence_count: 0, dropped_live_records: 0 },
  },
};
