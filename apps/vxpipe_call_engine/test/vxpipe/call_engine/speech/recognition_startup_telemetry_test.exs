defmodule Vxpipe.CallEngine.Speech.RecognitionStartupTelemetryTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, ConversationalSTT, Descriptor}
  alias Vxpipe.Providers.Deepgram.STTSession

  @event [:vxpipe, :call_engine, :provider, :failure]
  @options [model: "flux-general-en", encoding: :linear16, sample_rate: 16_000]

  setup do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(id, @event, &__MODULE__.observe/4, self())
    on_exit(fn -> :telemetry.detach(id) end)

    tree = start_supervised!({CapabilityTree, owner: self()})
    scope = CapabilityTree.scope(tree)
    # Force the reservation to fail synchronously after descriptor validation.
    :ok = stop_supervised(CapabilityTree)
    {:ok, scope: scope}
  end

  def observe(@event, measurement, metadata, pid),
    do: send(pid, {:failure, measurement, metadata})

  for mode <- [:native, :conversational, :acoustic] do
    test "#{mode} startup reports the selected recognizer if reservation fails", %{scope: scope} do
      {module, options} = provider(unquote(mode))
      assert {:ok, descriptor} = module.configure(options)
      assert :ok = Descriptor.validate_conversational_stt(descriptor)
      assert_start_failure(scope, {module, options}, :deepgram)
    end
  end

  test "a malformed wrapper is not sufficient to claim a provider label", %{scope: scope} do
    {wrapper, options} = provider(:conversational)
    invalid = Keyword.put(options, :vad, "invalid")
    assert {:error, _} = wrapper.configure(invalid)
    assert_start_failure(scope, {wrapper, invalid}, :other)
  end

  defp provider(:native), do: {STTSession, @options}

  defp provider(mode),
    do: {ConversationalSTT, [provider: STTSession, options: @options, vad: mode == :acoustic]}

  defp assert_start_failure(scope, selection, expected) do
    options = [
      owner: self(),
      tenant_id: "tenant",
      room_id: "room",
      incarnation_id: "generation",
      participant_id: "caller",
      connection_id: "connection",
      speech_scope: scope,
      provider: selection
    ]

    assert {:error, {:provider_start_failed, _}} = start_supervised({SpeechToText, options})

    assert_received {:failure, %{count: 1},
                     %{provider: ^expected, capability: :stt, category: :unavailable}}

    refute_received {:failure, _, _}
    refute_received {:vxpipe_usage_observations, _, _}
  end
end
