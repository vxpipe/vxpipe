defmodule Vxpipe.CallEngine.Speech.RestrictedSonicTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  alias Vxpipe.CallEngine.Speech.{
    Audio,
    CapabilityTree,
    Event,
    NativeBinding,
    Offering,
    Offerings,
    RestrictedSonic,
    Session
  }

  alias Vxpipe.CallEngine.{RoomRegistry, TestTenantCredentialSource, TextToSpeechRuntime}
  alias Vxpipe.Providers.Cartesia.TTS

  @dated "sonic-3.6-2026-08-27"
  @voice "db6b0ed5-d5d3-463d-ae85-518a07d3c2b4"

  test "a second host serves just the dated Sonic release in English" do
    assert {:ok, [restricted]} = RestrictedSonic.offerings()
    assert {:ok, original} = Offerings.resolve(:tts, "cartesia", @dated)
    assert restricted.model == original.model and restricted.variant == original.variant
    assert restricted.rules.languages == ["en"]
    assert restricted.encoding == :language
    assert Offering.hints(restricted, ["en-US"]) == ["en"]
    assert {:error, _} = Offerings.resolve(:tts, "reader", @dated)

    for model <- ["sonic-3", "sonic-3.5", "sonic-3.6"] do
      assert {:error, _} = Offerings.fetch([restricted], :tts, "reader", model)
    end

    assert {:error, _} = prepare(restricted, "en-US")
    refute_received {:tenant_credential_resolved, _, _, _}

    task =
      Task.async(fn ->
        assert {:ok, direct} = Offerings.resolve(:tts, "cartesia", @dated)
        assert direct.encoding == :locale

        assert {:ok, config} =
                 TTS.new(api_key: "direct", voice: @voice, model: @dated, language: "en-US")

        assert [message] = TTS.open_utterance(config, "direct", "Hello")
        Map.take(JSON.decode!(message), ~w(model_id language locale))
      end)

    assert {:ok, _} = Registry.register(RoomRegistry, {RestrictedSonic, @dated}, nil)
    assert {:ok, {RestrictedSonic, public}, private, descriptor} = prepare(restricted, "en")
    assert_received {:tenant_credential_resolved, "tenant", "reader", "default"}
    assert descriptor.usage_identity.provider == :reader
    assert descriptor.usage_identity.model == @dated
    tree = start_supervised!({CapabilityTree, owner: self()})

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: RestrictedSonic,
               options: public,
               private: private,
               usage: true
             )

    event(session, :ready)
    assert {:ok, %{ref: ref} = handle} = Session.speak(session, "Hello")
    event(session, :input_submitted)
    assert_receive {:reader_request, :authorized, payload}, 1000

    assert JSON.decode!(payload) == %{
             "engine" => "reader/august",
             "language" => "en",
             "voice" => @voice,
             "text" => "Hello"
           }

    assert_receive {:vxpipe_tts_timing, ^session, ^ref, {:word, [{"Hello", 0, 1}]}}, 1000
    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^ref} = audio}, 1000
    assert audio.usage.usage_identity == descriptor.usage_identity
    assert :ok = Session.ack_audio(session, audio)
    event(session, :completed)
    assert :ok = Session.settle_output(session, handle, 1)
    assert :ok = Session.close(session)
    assert Task.await(task) == %{"model_id" => @dated, "locale" => "en-US"}
    assert {:ok, ^original} = Offerings.resolve(:tts, "cartesia", @dated)
  end

  defp prepare(offer, language) do
    selection = %CapabilitySelection{
      provider: "reader",
      model: @dated,
      kind: :text_to_speech,
      credential_name: "default",
      options: %{"voice" => @voice},
      provider_options: %{},
      languages: [language]
    }

    bindings = %{{"tenant", "reader", "default"} => %{"api_key" => "second"}}
    source = {TestTenantCredentialSource, {self(), bindings}}

    with {:ok, selected, settings} <-
           NativeBinding.resolve(offer, selection, "tenant", credential_source: source),
         do: TextToSpeechRuntime.provider(selected, settings)
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 1000
    assert :ok = Session.ack(session, event)
  end
end
