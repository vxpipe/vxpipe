defmodule Vxpipe.Console.Test.STTRestartProbe do
  alias Vxpipe.CallEngine.{PlanStartup, ResolvedCallPlan, TestTenantCredentialSource}
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, ConversationalSTT, Event, Session}
  alias Vxpipe.Console.Test.ScribeTransport
  alias Vxpipe.Persistence.ResolvedPlanCodec
  alias Vxpipe.Providers.ElevenLabs.STTSession

  def run(path) do
    ResolvedCallPlan.ensure_data_loaded!()
    Code.ensure_loaded!(CapabilitySelection)
    modes = [:omitted, false, true]
    snapshots = path |> File.read!() |> :erlang.binary_to_term([:safe])
    true = Enum.all?(snapshots, fn {mode, _encoded, _identity} -> mode in modes end)
    Enum.each(snapshots, &prepare/1)
  end

  defp prepare({mode, encoded, identity}) do
    {:ok, plan} = ResolvedPlanCodec.decode(encoded)
    true = ResolvedPlanCodec.encode(plan) == encoded
    caller = Map.fetch!(plan.participants, "caller")

    true =
      CapabilitySelection.identity(caller.capabilities.speech_to_text, plan.tenant_id) == identity

    credential_source =
      {TestTenantCredentialSource,
       {self(),
        %{
          {plan.tenant_id, "elevenlabs", "default"} => %{"api_key" => "synthetic-restart-fixture"}
        }}}

    engine = Application.fetch_env!(:vxpipe_call_engine, Vxpipe.CallEngine.Application)

    {:ok, startup} =
      PlanStartup.new(plan,
        owner: self(),
        credential_source: credential_source,
        agent_runtime: Keyword.fetch!(engine, :agent_runtime),
        speech_to_text: [
          providers: %{
            STTSession => [
              enabled: true,
              wire_module: ScribeTransport,
              wire_options: [observer: self()],
              media_ingress: [
                maximum_frames: 50,
                maximum_bytes: 262_144,
                maximum_age_ms: 2_000,
                maximum_consecutive_overflows: 5
              ]
            ]
          }
        ]
      )

    runtime = Map.fetch!(startup.speech_to_text_runtimes, caller.participant_id)
    {ConversationalSTT, options} = runtime.provider
    local_vad = mode == true
    ^local_vad = caller.capabilities.speech_to_text.vad
    ^local_vad = Keyword.fetch!(options, :vad)
    STTSession = Keyword.fetch!(options, :provider)
    :vad = options |> Keyword.fetch!(:options) |> Keyword.fetch!(:commit_strategy)

    {:ok, supervisor} =
      Supervisor.start_link([{CapabilityTree, owner: self()}],
        strategy: :one_for_one,
        name: __MODULE__.Supervisor
      )

    [{CapabilityTree, tree, :supervisor, _modules}] = Supervisor.which_children(supervisor)

    {:ok, session, :starting} =
      Session.start(CapabilityTree.scope(tree),
        provider: ConversationalSTT,
        options: options,
        private: runtime.provider_private,
        start_timeout: 30_000
      )

    receive do
      {:vxpipe_speech, %Event{session: ^session, kind: :ready} = event} ->
        :ok = Session.ack(session, event)
    after
      30_000 -> raise "STT restart readiness timed out"
    end

    {:ok, descriptor} = Session.describe(session)
    expected_endpoint = if local_vad, do: :local_gap, else: :provider_gap
    ^expected_endpoint = descriptor.endpointing
    monitor = Process.monitor(Session.tree(session))
    :ok = Session.close(session)

    receive do
      {:DOWN, ^monitor, :process, _tree, _reason} -> :ok
    after
      5_000 -> raise "STT restart allocation did not retire"
    end

    :ok = Supervisor.stop(supervisor)
    IO.puts("STT restart snapshot verified: #{mode}")
  end
end

[path] = System.argv()
Vxpipe.Console.Test.STTRestartProbe.run(path)
