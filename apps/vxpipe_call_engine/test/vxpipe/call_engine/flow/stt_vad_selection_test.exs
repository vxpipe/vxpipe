defmodule Vxpipe.CallEngine.Flow.STTVADSelectionTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.CapabilityCatalog
  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  @path ["defaults", "capabilities", "speech_to_text"]
  @turn_controls [
    {"assemblyai", "assemblyai-stt-3-7-realtime-agent", :mode},
    {"inworld", "inworld/inworld-stt-1", :turn_detection},
    {"sarvam", "saaras:v4", :turn_detection}
  ]

  test "caller STT defaults to false and accepts booleans independently of upstream options" do
    for input <- selections() do
      assert {:ok, omitted} = CapabilitySelection.new(input, :speech_to_text, @path)
      assert omitted.vad == false

      for enabled <- [false, true] do
        assert {:ok, configured} =
                 CapabilitySelection.new(Map.put(input, :vad, enabled), :speech_to_text, @path)

        assert configured.vad == enabled
        assert {:ok, options} = CapabilityCatalog.speech_options(configured)
        refute Keyword.has_key?(options, :vad)
        assert {:ok, provider} = CapabilityCatalog.adapter(configured)

        assert {:ok, descriptor} =
                 Vxpipe.CallEngine.Speech.ConversationalSTT.configure(
                   provider: provider,
                   options: options,
                   vad: enabled
                 )

        assert descriptor.settings.vad == enabled

        assert descriptor.speech_start_evidence ==
                 if(enabled, do: :local_acoustic, else: :transcript)
      end
    end
  end

  for {provider, model, option} <- @turn_controls do
    test "#{provider} uses manual turn control only when local VAD is enabled" do
      input = %{provider: unquote(provider), model: unquote(model)}

      for {fields, expected} <- [
            {%{}, :automatic},
            {%{vad: false}, :automatic},
            {%{vad: true}, :manual}
          ] do
        assert {:ok, selection} =
                 CapabilitySelection.new(Map.merge(input, fields), :speech_to_text, @path)

        assert {:ok, options} = CapabilityCatalog.speech_options(selection)
        assert Keyword.fetch!(options, unquote(option)) == expected
      end
    end
  end

  test "invalid values and other capabilities reject vad at its field path" do
    input = %{provider: "morse", model: "morse"}

    for value <- [nil, "false", 0, %{}, []] do
      assert {:error, error} =
               CapabilitySelection.new(Map.put(input, :vad, value), :speech_to_text, @path)

      assert error.details["path"] == @path ++ ["vad"]
    end

    for kind <- [:text_to_speech, :speech_to_speech, :llm],
        value <- [false, true] do
      assert {:error, error} =
               CapabilitySelection.new(Map.put(input, :vad, value), kind, [Atom.to_string(kind)])

      assert error.details["path"] == [Atom.to_string(kind), "vad"]
    end
  end

  for {kind, invalid} <- [{:speech_to_text, nil}, {:text_to_speech, true}] do
    test "compiled #{kind} rejects vad set to #{inspect(invalid)}" do
      input = %{provider: "morse", model: "morse"}
      path = ["defaults", "capabilities", Atom.to_string(unquote(kind))]
      assert {:ok, selection} = CapabilitySelection.new(input, unquote(kind), path)

      assert {:error, %{code: :invalid_flow, details: %{"path" => ^path}}} =
               CapabilitySelection.validate(%{selection | vad: unquote(invalid)}, path)
    end
  end

  test "omitted and explicit VAD keep the selection IDs issued by v0.8.0" do
    input = %{provider: "morse", model: "morse"}
    assert {:ok, omitted} = CapabilitySelection.new(input, :speech_to_text, @path)

    assert {:ok, disabled} =
             CapabilitySelection.new(Map.put(input, :vad, false), :speech_to_text, @path)

    assert {:ok, enabled} =
             CapabilitySelection.new(Map.put(input, :vad, true), :speech_to_text, @path)

    assert omitted == disabled

    assert CapabilitySelection.identity(disabled, "tenant") ==
             "58efe82988edc460bf6d9fb06ef53efd9e6adaa9c6bfbb3b7a6935bb09b501e0"

    assert CapabilitySelection.identity(enabled, "tenant") ==
             "533e3cd58542051fff4842fd2446322aaca3a769c3a192864429dd1c5ff9f61e"
  end

  defp selections do
    [
      %{
        provider: "deepgram",
        model: "flux-general-en",
        options: %{encoding: "linear16", sample_rate: 48_000}
      },
      %{provider: "google", model: "gemini-3.5-transcribe-live"},
      %{provider: "cartesia", model: "ink-2"},
      %{provider: "elevenlabs", model: "scribe_v2_realtime"},
      %{provider: "morse", model: "morse"}
    ] ++
      Enum.map(@turn_controls, fn {provider, model, _option} ->
        %{provider: provider, model: model}
      end)
  end
end
