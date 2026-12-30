defmodule Vxpipe.CallEngine.Speech.TelemetryOfferingsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{CapabilityCatalog, Telemetry}
  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  @external_resource Path.expand("../../../fixtures/speech/installed.json", __DIR__)
  @inventory @external_resource |> File.read!() |> JSON.decode!()
  @kinds %{
    "stt" => {:stt, :speech_to_text},
    "tts" => {:tts, :text_to_speech},
    "sts" => {:sts, :speech_to_speech}
  }
  @event [:vxpipe, :call_engine, :provider, :failure]
  @audio [:vxpipe, :call_engine, :tts, :first_audio]
  @duplex Enum.find(@inventory, &(&1["model"] == "morse" and &1["capability"] == "sts"))
          |> Map.put("model", "morse-duplex")

  setup do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach_many(id, [@event, @audio], &__MODULE__.observe/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  def observe(key, _measurement, metadata, pid) when pid == self(), do: send(pid, {key, metadata})
  def observe(_, _, _, _), do: :ok

  for item <- [@duplex | @inventory] do
    @tag :speech_telemetry
    test "#{item["provider"]} #{item["capability"]} #{item["model"]} has a bounded operational label" do
      {capability, kind} = Map.fetch!(@kinds, unquote(item["capability"]))
      input = unquote(Macro.escape(Map.take(item, ~w(provider model options))))
      assert {:ok, selection} = CapabilitySelection.new(input, kind, [])
      assert {:ok, session} = CapabilityCatalog.adapter(selection)
      expected = if selection.provider == "morse_code", do: "morse", else: selection.provider
      :ok = Telemetry.provider_failure(capability, session, :provider_failed)

      assert_received {@event,
                       %{provider: label, capability: ^capability, category: :unavailable} =
                         metadata}

      assert map_size(metadata) == 3

      assert Atom.to_string(label) == expected,
             "#{inspect(session)} emitted #{inspect(label)}, expected #{expected}"
    end

    if item["capability"] == "tts" do
      @tag :speech_audio
      test "#{item["provider"]} #{item["model"]} attributes first audio to its own host" do
        input = unquote(Macro.escape(Map.take(item, ~w(provider model options))))
        assert {:ok, selection} = CapabilitySelection.new(input, :text_to_speech, [])
        assert {:ok, session} = CapabilityCatalog.adapter(selection)
        expected = if selection.provider == "morse_code", do: "morse", else: selection.provider
        :ok = Telemetry.tts_first_audio(Telemetry.started_at(), session)
        assert_received {@audio, %{provider: label} = audio}
        assert map_size(audio) == 1

        assert Atom.to_string(label) == expected,
               "#{inspect(session)} emitted #{inspect(label)}, expected #{expected}"
      end
    end
  end

  test "a recognition adapter cannot identify the host of the first synthesized audio" do
    :ok = Telemetry.tts_first_audio(Telemetry.started_at(), Vxpipe.Providers.Deepgram.STTSession)
    assert_received {@audio, %{provider: :other}}
  end

  for {kind, value} <- [
        {:tts, Vxpipe.Providers.Deepgram.STTSession},
        {:sts, Vxpipe.Providers.FishAudio.TTSSession},
        {:stt, Vxpipe.Providers.Google.DuplexSession},
        {:tts, Vxpipe.CallEngine.Speech.CompatibleSTT},
        {:stt, __MODULE__},
        {:sts, Vxpipe.Providers.APIKeyCredential},
        {:tts, "deepgram"},
        {:sts, :google},
        {:stt, %{provider: :deepgram}}
      ] do
    test "#{inspect(value)} cannot supply a label for #{kind}" do
      kind = unquote(kind)
      value = unquote(Macro.escape(value))
      :ok = Telemetry.provider_failure(kind, value, :provider_failed)
      assert_received {@event, %{provider: :other, capability: ^kind}}
    end
  end

  test "legacy native adapters and test-only recognizers keep scoped labels" do
    for {kind, session, expected} <- [
          {:stt, Vxpipe.Providers.Deepgram.Flux, :deepgram},
          {:stt, Vxpipe.CallEngine.Provider.MorseCodeSTT.Session, :morse},
          {:tts, Vxpipe.CallEngine.Provider.MorseCodeTTS.Session, :morse},
          {:stt, Vxpipe.CallEngine.Speech.CompatibleSTT, :fixture_flux},
          {:stt, Vxpipe.CallEngine.Speech.SegmentSTT, :fixture_segments},
          {:model, :req_llm, :req_llm},
          {:model, :local_fixture, :local_fixture}
        ] do
      :ok = Telemetry.provider_failure(kind, session, :provider_failed)
      assert_received {@event, %{provider: ^expected, capability: ^kind}}
    end
  end
end
