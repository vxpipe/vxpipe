defmodule Vxpipe.CallEngine.Speech.RecognitionFixture do
  @moduledoc false
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]
  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.MediaPolicy.{Effective, Snapshot}
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, STTBinding}
  alias Vxpipe.CallEngine.{SpeechToTextRuntime, TestTenantCredentialSource}
  alias Vxpipe.CallEngine.TestSpeechToTextTransport, as: Wire

  def selection(provider, model, options \\ []) do
    %CapabilitySelection{
      kind: :speech_to_text,
      provider: provider,
      model: model,
      credential_name: "default",
      provider_options: %{},
      vad: Keyword.get(options, :vad, false),
      languages: Keyword.get(options, :languages, []),
      options: %{
        "encoding" => Keyword.get(options, :encoding, "linear16"),
        "sample_rate" => 16_000
      }
    }
  end

  def resolve(adapter, selection, payload, options \\ []) do
    tenant = Keyword.get(options, :tenant, "demo")

    source =
      {TestTenantCredentialSource,
       {self(), %{{tenant, selection.provider, "default"} => payload}}}

    wire = [
      wire_module: Wire,
      wire_options: [observer: self(), ready_on_start: Keyword.get(options, :ack, false)]
    ]

    STTBinding.resolve(adapter, selection, tenant,
      credential_source: source,
      speech_to_text: [providers: %{adapter => wire}]
    )
  end

  def start(adapter, selection, payload, options \\ []) do
    assert {:ok, {^adapter, config} = native, settings} =
             resolve(adapter, selection, payload, options)

    assert {:ok, public, private} = SpeechToTextRuntime.provider(native, settings)

    assert {:ok, wrapped, credentials} =
             SpeechToTextRuntime.conversation(selection, public, private)

    tenant = Keyword.get(options, :tenant, "demo")
    identity = SpeechToTextRuntime.usage_identity(adapter, config)
    assert {:ok, provider} = SpeechProviderResolution.usage_provider(tenant, selection, identity)
    assert provider.name == selection.provider
    assert provider.model == selection.model
    assert provider.integration_id == CapabilitySelection.identity(selection, tenant)
    tree = start_supervised!({CapabilityTree, owner: self()})

    policy = %Snapshot{
      revision: 0,
      present_participant_ids: MapSet.new(["caller"]),
      effective: %Effective{
        audio_routes: :unrestricted,
        transcript_routes: :unrestricted,
        record_audio: true,
        save_transcripts: Keyword.get(options, :save, true)
      }
    }

    args = [
      owner: self(),
      tenant_id: tenant,
      room_id: "room",
      incarnation_id: "incarnation",
      participant_id: "caller",
      connection_id: "connection",
      speech_scope: CapabilityTree.scope(tree),
      provider: wrapped,
      provider_private: Keyword.merge(credentials, Keyword.get(options, :private, [])),
      initial_policy: policy,
      usage: [call_id: "call", participant_id: "caller", activation_id: nil, provider: provider]
    ]

    capability = start_supervised!({SpeechToText, args})
    assert_receive {:test_stt_transport_started, wire, connection}, 2_000
    assert_receive {:vxpipe_stt_signal, ^capability, _, %{kind: :connected}}, 2_000
    assert :ok = Vxpipe.CallEngine.MediaPolicy.Enforcer.apply(capability, policy, 1_000)
    {capability, wire, connection}
  end

  def disconnect(capability, wire) do
    monitor = Process.monitor(capability)
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:vxpipe, :call_engine, :provider, :failure],
        &__MODULE__.forward/4,
        {self(), capability}
      )

    try do
      Wire.disconnect(wire, :closed)
      assert_receive {:DOWN, ^monitor, :process, ^capability, :provider_failed}, 2_000

      assert_received {:recognizer_failure, %{count: 1},
                       %{capability: :stt, provider: label, category: :unavailable}}

      refute_received {:recognizer_failure, _, _}
      label
    after
      :telemetry.detach(handler)
    end
  end

  def forward(_, measurements, metadata, {owner, capability}) when self() == capability,
    do: send(owner, {:recognizer_failure, measurements, metadata})

  def forward(_, _, _, _), do: :ok
end
