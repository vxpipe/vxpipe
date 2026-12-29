defmodule Vxpipe.CallEngine.Speech.ReceiptSynthesisHostTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  alias Vxpipe.CallEngine.Speech.{
    AlternateReceipts,
    Audio,
    CapabilityTree,
    Event,
    NativeBinding,
    Offerings,
    PlaybackText,
    Session
  }

  alias Vxpipe.CallEngine.{TestTenantCredentialSource, TextToSpeechRuntime}
  alias Vxpipe.CallEngine.TestTextToSpeechTransport, as: Wire

  test "a second host serves the English Flux variant with a different wire ID and receipt protocol" do
    assert {:ok, direct} = Offerings.resolve(:tts, "deepgram", "flux")
    assert {:ok, [offer]} = AlternateReceipts.offerings()
    assert direct.model == offer.model and direct.variant == offer.variant
    assert direct.rules.timing == :receipt and offer.rules.timing == :receipt
    assert offer.rules.sample_rates == [16_000]
    refute offer.protocol == direct.protocol

    assert {:ok, %{id: "haley", name: "Haley"}} =
             offer.protocol.get(%{model: offer.id}, "haley", nil, [])

    assert {:error, _} = Offerings.resolve(:tts, "relay", offer.id)
    assert {:error, _} = prepare(offer, %{model: "flux-haley-en"})

    assert {:error, _} =
             prepare(offer, %{options: %{"voice" => "haley", "sample_rate" => 24_000}})

    assert {:error, _} = prepare(offer, %{options: %{"voice" => "unlisted"}})
    refute_received {:tenant_credential_resolved, _, _, _}

    tree = start_supervised!({CapabilityTree, owner: self()})
    assert {:ok, {AlternateReceipts, public}, private, descriptor} = prepare(offer)
    assert_received {:tenant_credential_resolved, "tenant", "relay", "default"}

    assert descriptor.usage_identity == %{
             provider: :relay,
             model: :relay_flux,
             provenance: :provider_reported
           }

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: AlternateReceipts,
               options: public,
               private: private,
               usage: true
             )

    assert_receive {:test_tts_transport_started, wire, {:relay, "reader/en", "haley", :matched}},
                   1_000

    Wire.deliver_control(wire, :connected)
    assert %Event{readiness: :provider_acknowledged} = event(session, :ready)

    first = interrupt(session, wire, descriptor, {"One", "two"}, nil)
    second = interrupt(session, wire, descriptor, {"A", "B"}, first)
    assert first != second

    %{ref: third} = handle = speak(session, wire, "Completed")
    Wire.deliver_control(wire, {:stopped, second, "A", "B"})
    Wire.deliver_control(wire, {:finished, first})
    Wire.deliver_control(wire, {:finished, third})
    assert %Event{request_ref: ^third, usage: usage} = event(session, :completed)
    assert usage.input_characters == 9
    assert usage.generated_bytes == 6400
    refute_received {:vxpipe_tts_timing, ^session, ^third, _}
    assert :ok = Session.settle_output(session, handle, 200)

    ref = Process.monitor(wire)
    assert :ok = Session.close(session)
    assert_receive {:DOWN, ^ref, :process, ^wire, _}, 1_000
    assert {:ok, ^direct} = Offerings.resolve(:tts, "deepgram", "flux")
  end

  defp speak(session, wire, text) do
    assert {:ok, %{ref: request} = handle} = Session.speak(session, text)
    assert_receive {:test_tts_control, ^wire, {:read, ^request, ^text}}, 1_000
    assert %Event{request_ref: ^request} = event(session, :input_submitted)
    ref = Wire.deliver_audio_with_result(wire, :binary.copy(<<0, 0>>, 3200))
    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^request} = audio}, 1_000
    assert :ok = Session.ack_audio(session, audio)
    assert_receive {:test_tts_audio_result, ^ref, :ok}, 1_000
    handle
  end

  defp interrupt(session, wire, descriptor, {heard, remaining}, earlier) do
    text = heard <> " " <> remaining
    %{ref: request} = speak(session, wire, text)
    assert {:ok, ticket} = Session.fence_output(session, request)
    assert {:ok, playback} = Session.cancel(session, ticket, 100)
    assert_receive {:test_tts_control, ^wire, {:stop, ^request, 100}}, 1_000
    if earlier, do: Wire.deliver_control(wire, {:stopped, earlier, "One", "two"})
    Wire.deliver_control(wire, {:stopped, request, heard, remaining})

    assert_receive {:vxpipe_tts_timing, ^session, ^request, {:receipt, _, _} = receipt}, 1_000
    assert {:receipt, ^heard, ^remaining} = receipt

    assert {:cut, ^heard, :receipt} =
             PlaybackText.cut(PlaybackText.add(nil, receipt), text, playback.request_played_ms)

    assert %Event{request_ref: ^request, usage: usage} = event(session, :cancelled)
    assert usage.usage_identity == descriptor.usage_identity
    assert usage.input_characters == String.length(text)
    assert usage.generated_bytes == 6400
    request
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 1_000
    assert :ok = Session.ack(session, event)
    event
  end

  defp prepare(offer, overrides \\ %{}) do
    selection = %CapabilitySelection{
      provider: "relay",
      model: offer.id,
      kind: :text_to_speech,
      credential_name: "default",
      options: %{"voice" => "haley"},
      provider_options: %{}
    }

    bindings = %{{"tenant", "relay", "default"} => %{"api_key" => "offline-fixture"}}
    source = {TestTenantCredentialSource, {self(), bindings}}
    opts = [providers: %{AlternateReceipts => [wire_options: [observer: self()]]}]

    with {:ok, selected, settings} <-
           NativeBinding.resolve(offer, Map.merge(selection, overrides), "tenant",
             credential_source: source,
             text_to_speech: opts
           ),
         do: TextToSpeechRuntime.provider(selected, settings)
  end
end
