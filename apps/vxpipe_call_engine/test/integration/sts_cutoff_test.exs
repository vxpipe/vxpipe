defmodule Vxpipe.CallEngine.Integration.STSCutoffTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.OutputTranscript
  alias Vxpipe.CallEngine.CutoffModels
  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, Session}
  alias Vxpipe.Providers.{FishAudio, Google, OpenAI}

  @moduletag timeout: 75_000
  @moduletag :capture_log
  @frame_bytes 20 * 48
  @opening_bytes 320 * 48
  @phrase "Quick brown fox jumps over the lazy dog and runs across the field."
  @instructions "Start with exactly this sentence in English and say nothing else. " <> @phrase

  for {provider, model, basis} <- CutoffModels.hosted(:sts) do
    @tag live_model_cutoff: model, live_provider_cutoff: provider
    test "#{provider} #{model} checks interruption handling for live #{basis} evidence" do
      check(unquote(provider), unquote(model), unquote(basis))
    end
  end

  defp check(provider, model, basis) do
    assert System.get_env("VXPIPE_LIVETESTS_RUNNER") == "1", "use bin/livetests run"
    tree = start_supervised!({CapabilityTree, owner: self()})
    {module, options, config} = configure(provider, model)

    assert {:ok, %{output_timing: ^basis}} = module.configure(options)

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: module,
               options: options,
               private: [config: config],
               owner: self(),
               start_timeout: 20_000
             )

    try do
      await_ready(session)
      context = make_ref()
      start(session, context, provider)

      result =
        collect(session, context, provider, %{
          handle: nil,
          bytes: 0,
          opening: <<>>,
          fragments: [],
          pending_text: nil,
          word_spans: nil,
          cancelled?: false
        })

      verify(session, basis, result)
    after
      Session.close(session)
    end
  end

  defp configure("google", model) do
    options = [model: model, voice: "Kore"]

    {:ok, config} =
      Google.STS.new(
        [api_key: System.fetch_env!("GEMINI_API_KEY"), system_prompt: @instructions] ++ options
      )

    {Google.STSSession, [response_start?: true] ++ options, config}
  end

  defp configure("openai", model) do
    options = [model: model, backend_model: OpenAI.GPTLive.default_backend(model)]

    {:ok, config} =
      OpenAI.GPTLive.new(
        [api_key: System.fetch_env!("OPENAI_API_KEY"), system_prompt: @instructions] ++ options
      )

    {OpenAI.GPTLiveSession, options, config}
  end

  defp configure("fish_audio", model) do
    {:ok, config} =
      FishAudio.Live.new(api_key: System.fetch_env!("FISHAUDIO_API_KEY"), model: model)

    {FishAudio.LiveSession, [model: model], config}
  end

  defp await_ready(session) do
    receive do
      {:vxpipe_speech, %Event{session: ^session, kind: :ready} = event} ->
        :ok = Session.ack(session, event)

      {:vxpipe_speech_closed, ^session, reason} ->
        flunk("provider session closed during setup #{inspect(reason)}")
    after
      20_000 -> flunk("provider session did not become ready")
    end
  end

  defp start(session, context, "fish_audio") do
    ref = make_ref()
    assert :ok = Session.reply(session, {:speak, ref, @phrase}, response_context: context)
    assert :ok = Session.reply(session, {:finish, ref}, response_context: context)
  end

  defp start(session, context, _),
    do: assert(:ok = Session.begin_opening(session, :generated, response_context: context))

  defp collect(session, context, provider, result) do
    receive do
      {:vxpipe_speech, %Event{session: ^session} = event} ->
        assert :ok = Session.ack(session, event)

        case track(session, event, result) do
          :done -> result
          next -> collect(session, context, provider, next)
        end

      {:vxpipe_speech_audio, %Audio{session: ^session} = audio} ->
        assert result.handle.ref == audio.request_ref
        assert :ok = Session.validate_audio(session, audio)
        assert :ok = Session.ack_audio(session, audio)
        result = track_audio(provider, result, audio.payload)
        result = maybe_cancel(session, context, provider, result)
        collect(session, context, provider, result)

      {:vxpipe_speech_closed, ^session, reason} ->
        flunk("provider session closed during speech #{inspect(reason)}")
    after
      20 ->
        if provider == "openai",
          do:
            assert(
              :ok =
                Session.push_audio(session, :binary.copy(<<0>>, 960), response_context: context)
            )

        collect(session, context, provider, result)
    end
  end

  # Retain at most the pre-roll and activation frame for the PCM check.
  defp track_audio(provider, result, pcm) do
    result = %{result | bytes: result.bytes + byte_size(pcm)}

    if provider == "openai" and byte_size(result.opening) < @opening_bytes do
      take = min(byte_size(pcm), @opening_bytes - byte_size(result.opening))
      %{result | opening: result.opening <> binary_part(pcm, 0, take)}
    else
      result
    end
  end

  defp maybe_cancel(session, context, "fish_audio", %{cancelled?: false, bytes: count} = result)
       when count >= 100_800 do
    assert :ok =
             Session.reply(session, {:cancel, result.handle.turn_ref}, response_context: context)

    %{result | cancelled?: true}
  end

  defp maybe_cancel(_, _, _, result), do: result

  defp track(session, %Event{kind: :response_started, turn_ref: turn}, %{handle: nil} = result) do
    {:ok, handle} = Session.admit_output(session, turn)
    %{result | handle: handle}
  end

  defp track(
         _,
         %Event{kind: :output_transcript, turn_ref: turn} = event,
         %{handle: %{turn_ref: turn}} = result
       ) do
    if event.output_ref do
      assert event.output_ref == result.handle.ref

      %{
        result
        | fragments: [{event.audio_start_ms, event.audio_end_ms, event.text} | result.fragments]
      }
    else
      %{result | pending_text: event.text, word_spans: event.word_spans}
    end
  end

  defp track(_, %Event{kind: :output_completed, turn_ref: turn}, %{handle: %{turn_ref: turn}}),
    do: :done

  defp track(_, %Event{kind: :failed}, _), do: flunk("provider session failed")
  defp track(_, _, result), do: result

  defp verify(session, :receipt, output) do
    assert output.cancelled?
    assert [{0, ms, text}] = output.fragments
    played = div(output.bytes, 48)
    assert ms > 0
    assert String.starts_with?(@phrase, text) and text != "" and text != @phrase
    assert OutputTranscript.prefix(output, ms, :receipt) == text
    assert OutputTranscript.prefix(output, ms - 1, :receipt) == nil
    expected = if ms <= played, do: text
    assert OutputTranscript.prefix(output, played, :receipt) == expected
    assert :ok = Session.settle_output(session, output.handle, played)

    IO.puts(
      "cutoff evidence aligned receipt at #{ms} ms for #{played} ms credited, accepted #{ms <= played}"
    )
  end

  defp verify(session, :optional_word, %{word_spans: nil} = output) do
    duration = div(output.bytes, 48)
    assert duration > 200
    assert is_binary(output.pending_text) and length(String.split(output.pending_text)) >= 3
    assert OutputTranscript.text(output, duration) == output.pending_text
    assert OutputTranscript.prefix(output, div(duration, 2), :optional_word) == nil
    assert :ok = Session.settle_output(session, output.handle, div(duration, 2))
    IO.puts("cutoff evidence google untimed, no cut at #{div(duration, 2)} ms")
  end

  defp verify(session, type, output) do
    duration = div(output.bytes, 48)
    assert duration > 200

    full =
      if output.fragments == [],
        do: output.pending_text || "",
        else: Enum.map_join(Enum.reverse(output.fragments), "", &elem(&1, 2))

    assert length(String.split(full)) >= 3, "provider session returned insufficient output"
    assert OutputTranscript.prefix(output, 0, type) == nil
    if type == :fragment, do: verify_opening(output, full)

    # A provider may emit several words in one fragment. Check the first
    # actual change to a later word instead of assuming one delta per word.
    {ms, prefix} =
      Enum.find_value(1..duration, fn ms ->
        prefix = OutputTranscript.prefix(output, ms, type)
        if is_binary(prefix) and length(String.split(prefix)) >= 2, do: {ms, prefix}
      end) || flunk("missing playback boundary")

    previous = OutputTranscript.prefix(output, ms - 1, type)
    assert is_binary(previous) and length(String.split(previous)) == 1
    assert String.starts_with?(prefix, previous)
    assert String.starts_with?(full, prefix) and prefix != full and ms < duration
    assert length(String.split(prefix)) < length(String.split(full))
    assert :ok = Session.settle_output(session, output.handle, ms)
    IO.puts("cutoff evidence #{type} at #{ms} ms of #{duration} ms")
  end

  defp verify_opening(output, full) do
    {start_ms, _, _} = List.last(output.fragments)
    assert start_ms in 0..300//20
    peaks = for <<frame::binary-size(@frame_bytes) <- output.opening>>, do: peak(frame)
    {before, [onset | _]} = Enum.split(peaks, div(start_ms, 20))
    assert Enum.all?(before, &(&1 <= 1_000))
    assert onset > 300
    assert OutputTranscript.prefix(output, start_ms, :fragment) == nil
    first = OutputTranscript.prefix(output, start_ms + 1, :fragment)
    assert is_binary(first) and length(String.split(first)) == 1
    assert String.starts_with?(full, first)

    IO.puts(
      "cutoff evidence openai first caption at #{start_ms} ms, #{Enum.count(before, &(&1 == 0))} zero frames"
    )
  end

  defp peak(frame) do
    for <<sample::signed-little-16 <- frame>>, reduce: 0 do
      level -> max(level, abs(sample))
    end
  end
end
