import Config

# Offline STS sessions are reachable by exact saved ID only in a test build.
config :vxpipe_call_engine, :google_test_sessions, Vxpipe.CallEngine.Speech.AlternateTwoWay

# Offline recognition adapters have fixed test-only labels. This grants no
# discovery, credential or Flow admission rights.
config :vxpipe_call_engine, :stt_telemetry_labels, %{
  Vxpipe.CallEngine.Speech.CompatibleSTT => :fixture_flux,
  Vxpipe.CallEngine.Speech.SegmentSTT => :fixture_segments
}

config :vxpipe_persistence, Vxpipe.Persistence.Repo,
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

config :vxpipe_call_engine, Vxpipe.CallEngine.Application,
  credential_source: {Vxpipe.CallEngine.TestSpeechCredentialSource, :synthetic},
  agent_runtime: [
    implementation: :agent_runtime,
    fixture:
      {Vxpipe.CallEngine.Diagnostics.AgentRuntimeModelProvider,
       [fixture: Vxpipe.CallEngine.Diagnostics.ModelFixture]},
    tool_invocation_timeout_ms: 30_000,
    maximum_tool_invocations: 4,
    maximum_completed_requests: 32,
    maximum_model_context_bytes: 262_144,
    model_context_timeout_ms: 1_000,
    maximum_pending_requests: 4,
    maximum_output_bytes: 65_536,
    maximum_tool_result_bytes: 16_384,
    request_timeout_ms: 30_000
  ],
  model_fixture: [
    enabled: true,
    default_scenario: :success,
    delay_ms: 0,
    response: "Local fixture response."
  ],
  telemetry: [sample_interval_ms: 3_600_000]

config :vxpipe_console, Vxpipe.Console.Endpoint,
  secret_key_base: String.duplicate("test-only-", 8)

config :vxpipe_console, :operator_login_secret, String.duplicate("test-operator-only-", 4)
