defmodule Vxpipe.CallEngine.Speech.CompatibleSTTTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log
  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  alias Vxpipe.CallEngine.Speech.{
    CapabilityTree,
    CompatibleSTT,
    ConversationalSTT,
    RecognitionFixture,
    Session,
    STTOfferings
  }

  alias Vxpipe.CallEngine.TestSpeechToTextTransport, as: Wire

  @credentials %{"account" => "demo1", "token" => "synthetic-token"}

  test "a host with no saved aliases accepts only its exact ID before authentication" do
    for changed <- [
          %{selection() | model: "flux"},
          %{selection() | vad: true},
          %{selection() | provider_options: %{"protocol" => "other"}}
        ] do
      assert {:error, _} = RecognitionFixture.resolve(CompatibleSTT, changed, @credentials)
      refute_received {:tenant_credential_resolved, _, _, _}
    end

    assert {:ok, _, _} = RecognitionFixture.resolve(CompatibleSTT, selection(), @credentials)
    assert_received {:tenant_credential_resolved, "demo", "fixture_flux", "default"}
  end

  test "only the test-scoped catalog admits the compatible selection" do
    refute match?({:ok, _}, STTOfferings.installed("fixture_flux"))
    direct = %{selection() | provider: "deepgram", model: "flux-general-en"}
    assert :ok = CapabilitySelection.validate(direct, [])
    assert {:error, %{code: :invalid_flow}} = CapabilitySelection.validate(selection(), [])
    assert [%{id: "deepgram/flux"}] = CompatibleSTT.models()

    for fields <- [[vad: true], [encoding: "opus"], [languages: ["en"]]] do
      assert {:error, _} =
               RecognitionFixture.resolve(CompatibleSTT, selection(fields), @credentials)
    end

    for payload <- [
          %{},
          Map.delete(@credentials, "token"),
          Map.put(@credentials, "account", "bad/path")
        ] do
      assert {:error, _} = RecognitionFixture.resolve(CompatibleSTT, selection(), payload)
    end
  end

  test "a shared decoder without forced boundaries cannot use local VAD even at startup" do
    options = [model: "deepgram/flux", encoding: :linear16, sample_rate: 16_000]
    assert {:ok, descriptor} = CompatibleSTT.configure(options)
    refute descriptor.turn_finalize?

    assert {:error, :invalid_configuration} =
             ConversationalSTT.configure(provider: CompatibleSTT, options: options, vad: true)
  end

  test "a live native turn cannot send a disabled command through a shared decoder" do
    assert {:ok, native, settings} =
             RecognitionFixture.resolve(CompatibleSTT, selection(), @credentials, ack: true)

    assert {:ok, {CompatibleSTT, public}, private} =
             Vxpipe.CallEngine.SpeechToTextRuntime.provider(native, settings)

    refute inspect(private) =~ "synthetic-token"
    tree = start_supervised!({CapabilityTree, owner: self()})

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: CompatibleSTT,
               options: public,
               private: private
             )

    assert_receive {:test_stt_transport_started, wire, _}, 1_000

    assert_receive {:vxpipe_speech,
                    %{session: ^session, kind: :ready, readiness: :provider_acknowledged} = event},
                   1_000

    assert :ok = Session.ack(session, event)
    deliver(wire, "StartOfTurn", 1, "hello")

    for kind <- [:speech_started, :transcript] do
      assert_receive {:vxpipe_speech, %{session: ^session, kind: ^kind} = event}, 1_000
      assert :ok = Session.ack(session, event)
    end

    assert {:error, :unsupported_operation} = Session.input_activity(session, :ended)
    refute_received {:test_stt_control, ^wire, _}
    assert :ok = Session.close(session)
  end

  test "the wrapped recognizer attributes failures to the serving host" do
    {capability, wire, _} =
      RecognitionFixture.start(CompatibleSTT, selection(), @credentials,
        ack: true,
        tenant: "second"
      )

    assert RecognitionFixture.disconnect(capability, wire) == :fixture_flux
    assert_received {:vxpipe_usage_observations, ^capability, [started, failed]}
    assert failed.tenant_id == "second"
    assert failed.outcome == :failed
    assert started.provider == failed.provider
    assert started.provider.name == "fixture_flux"
  end

  test "a repeated sequence never revises the transcript or bills the model author" do
    {capability, wire, connection} =
      RecognitionFixture.start(CompatibleSTT, selection(), @credentials, ack: true)

    assert connection == %{path: ["demo1", "@fixture/flux"], authenticated?: true}
    deliver(wire, "StartOfTurn", 1, "hel")
    deliver(wire, "Update", 1, "duplicate")
    deliver(wire, "EndOfTurn", 2, "hello")

    assert_receive {:vxpipe_stt_signal, ^capability, _, %{kind: :turn_ended, text: "hello"}},
                   2_000

    refute_received {:vxpipe_stt_signal, ^capability, _, %{text: "duplicate"}}
    refute_received {:test_stt_control, ^wire, _}
    assert :ok = SpeechToText.finish_usage(capability)
    assert_received {:vxpipe_usage_observations, ^capability, [started]}
    assert_received {:vxpipe_usage_observations, ^capability, [duration]}
    assert_received {:vxpipe_usage_observations, ^capability, [characters]}
    amounts = [duration, characters]
    assert_received {:vxpipe_usage_observations, ^capability, [terminal]}
    assert terminal.outcome == :succeeded
    assert Enum.sort(Enum.map(amounts, & &1.measurement.quantity)) == [5, 400]

    for record <- [started, terminal | amounts] do
      assert record.provider.name == "fixture_flux"
      assert record.provider.model == "deepgram/flux"
      assert record.provider.request_id == "fixture-ready"
      assert record.attempt_id == started.attempt_id
    end

    refute_received {:vxpipe_usage_observations, ^capability, _}
  end

  defp selection(opts \\ []),
    do: RecognitionFixture.selection("fixture_flux", "deepgram/flux", opts)

  defp deliver(wire, event, seq, text) do
    frame = %{
      type: "TurnInfo",
      event: event,
      request_id: "fixture-ready",
      sequence_id: seq,
      transcript: text,
      turn_index: 0,
      trigger: "model",
      words: [],
      audio_window_start: 0.0,
      audio_window_end: 0.4,
      end_of_turn_confidence: 0.9
    }

    Wire.deliver(wire, JSON.encode!(frame))
  end
end
