defmodule Vxpipe.CallEngine.Integration.TTSCutoffTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine.CutoffModels
  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, Session, PlaybackText}

  alias Vxpipe.Providers.{
    AssemblyAI,
    Cartesia,
    Deepgram,
    ElevenLabs,
    Inworld,
    LiveModels,
    MiniMax,
    Rime,
    Soniox
  }

  @moduletag timeout: 60_000
  @moduletag :capture_log
  @phrase "Quick brown fox jumps over the lazy dog."
  # No spaces at the first two boundaries. A script-only matcher would
  # credit all three words at the first timed character.
  @character_phrase "أجل؟نعم؟ربما؟ كيف يمكنني مساعدتك اليوم؟"
  @adapters %{
    "cartesia" => Cartesia.TTS,
    "elevenlabs" => ElevenLabs.TTS,
    "inworld" => Inworld.TTS,
    "soniox" => Soniox.TTS,
    "assemblyai" => AssemblyAI.TTS,
    "minimax" => MiniMax.TTS,
    "rime" => Rime.TTS
  }

  for {provider, model, basis} <- CutoffModels.hosted(:tts) do
    @tag live_model_cutoff: model, live_provider_cutoff: provider
    test "#{provider} #{model} cuts a real utterance at a credited playback boundary" do
      check(unquote(provider), unquote(model), unquote(basis))
    end
  end

  defp check(provider, model, basis) do
    assert System.get_env("VXPIPE_LIVETESTS_RUNNER") == "1", "use bin/livetests run"
    tree = start_supervised!({CapabilityTree, owner: self()})
    {options, config} = config(provider, model)
    {:ok, adapter} = Vxpipe.Providers.Registry.resolve_capability(provider, :tts)

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: adapter,
               options: options,
               private: [config: config],
               start_timeout: 15_000
             )

    try do
      assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}, 15_000
      :ok = Session.ack(session, ready)

      text = phrase(basis)

      assert {:ok, %{ref: ref}} = Session.speak(session, text)
      {ms, timing} = collect(session, ref, basis, 0, nil, config.sample_rate)
      verify(session, ref, text, basis, ms, timing)
    after
      Session.close(session)
    end
  end

  defp phrase(:receipt), do: String.duplicate(@phrase <> " ", 6) |> String.trim()
  defp phrase(:character), do: @character_phrase
  defp phrase(_), do: @phrase

  defp config("deepgram", _) do
    options = [
      model: LiveModels.speech("deepgram", :tts),
      encoding: :linear16,
      sample_rate: 48_000
    ]

    {options,
     Deepgram.FluxTextToSpeech.new!([api_key: System.fetch_env!("DEEPGRAM_API_KEY")] ++ options)}
  end

  defp config(provider, model) do
    options =
      case provider do
        "rime" ->
          [model: model, speaker: "astra", sample_rate: 24_000]

        "soniox" ->
          [model: model, voice: "Adrian", language: "ar", sample_rate: 24_000]

        "elevenlabs" when model == "eleven_flash_v2_5" ->
          [
            model: model,
            voice: LiveModels.speech(provider, :tts_voice),
            language: "ar",
            sample_rate: 24_000
          ]

        _ ->
          [model: model, voice: LiveModels.speech(provider, :tts_voice), sample_rate: 24_000]
      end

    extra = if provider == "soniox", do: [region: System.get_env("SONIOX_REGION", "us")], else: []
    key = System.fetch_env!(String.upcase(provider) <> "_API_KEY")
    {:ok, config} = Map.fetch!(@adapters, provider).new([api_key: key] ++ options ++ extra)
    {options, config}
  end

  defp collect(session, ref, basis, bytes, timing, rate) do
    receive do
      {:vxpipe_speech_audio, %Audio{session: ^session, request_ref: ^ref, payload: pcm} = audio} ->
        assert :ok = Session.validate_audio(session, audio)
        assert :ok = Session.ack_audio(session, audio)
        count = bytes + byte_size(pcm)

        if basis == :receipt and count >= 2 * rate,
          do: {1000, timing},
          else: collect(session, ref, basis, count, timing, rate)

      {:vxpipe_tts_timing, ^session, ^ref, evidence} ->
        collect(session, ref, basis, bytes, PlaybackText.add(timing, evidence), rate)

      {:vxpipe_speech,
       %Event{session: ^session, request_ref: ^ref, kind: :input_submitted} = event} ->
        :ok = Session.ack(session, event)
        collect(session, ref, basis, bytes, timing, rate)

      {:vxpipe_speech, %Event{session: ^session, request_ref: ^ref, kind: :completed} = event} ->
        :ok = Session.ack(session, event)
        {div(bytes * 500, rate), timing || trailing(session, ref)}

      {:vxpipe_speech_closed, ^session, _} ->
        flunk("session closed during synthesis")
    after
      20_000 -> flunk("no credited synthesis")
    end
  end

  defp trailing(session, ref) do
    assert_receive {:vxpipe_tts_timing, ^session, ^ref, evidence}, 3000
    PlaybackText.add(nil, evidence)
  end

  defp verify(session, ref, text, :receipt, ms, _) do
    {:ok, ticket} = Session.fence_output(session, ref)
    assert {:ok, _} = Session.cancel(session, ticket, ms)
    assert_receive {:vxpipe_tts_timing, ^session, ^ref, :receipt_pending}, 1000
    timing = trailing(session, ref)
    assert_receive {:vxpipe_speech, %Event{request_ref: ^ref, kind: :cancelled} = event}, 5000
    :ok = Session.ack(session, event)
    assert {:cut, prefix, :receipt} = PlaybackText.cut(timing, text, ms)
    assert byte_size(prefix) > 0 and byte_size(prefix) < byte_size(text)
    assert String.starts_with?(text, prefix)
    IO.puts("cutoff evidence receipt at #{ms} ms, #{byte_size(prefix)} bytes")
  end

  defp verify(session, ref, text, basis, duration, timing) do
    assert duration > 200
    assert {:cut, "", ^basis} = PlaybackText.cut(timing, text, 0)
    # Search only within credited PCM. Require distinct, ordered spoken boundaries.
    [one, two, three] =
      if basis == :character,
        do: ["أجل", "أجل؟نعم", "أجل؟نعم؟ربما"],
        else: ["Quick", "Quick brown", "Quick brown fox"]

    first = boundary(timing, text, duration, basis, one)
    second = boundary(timing, text, duration, basis, two)
    third = boundary(timing, text, duration, basis, three)
    assert first < second and second < third and third < duration
    assert prefix(timing, text, second - 1, basis) == one
    {:ok, ticket} = Session.fence_output(session, ref)
    assert {:ok, %{request_played_ms: ^second}} = Session.cancel(session, ticket, second)
    IO.puts("cutoff evidence #{basis} at #{second} ms, third at #{third} ms of #{duration} ms")
  end

  defp boundary(timing, text, duration, basis, prefix) do
    Enum.find(1..duration, fn ms ->
      prefix(timing, text, ms, basis) == prefix
    end) || flunk("missing #{prefix} boundary")
  end

  defp prefix(timing, text, ms, basis) do
    assert {:cut, spoken, ^basis} = PlaybackText.cut(timing, text, ms)
    # Punctuation may have its own timestamp before the next word.
    String.trim_trailing(spoken, "؟")
  end
end
