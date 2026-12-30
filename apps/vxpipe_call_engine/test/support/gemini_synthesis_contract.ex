defmodule Vxpipe.CallEngine.GeminiSynthesisContract do
  @moduledoc false
  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, Session}

  def check(provider, model, session_module, config) do
    tree = start_supervised!({CapabilityTree, owner: self()})

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: session_module,
               options: [model: model, voice: config.voice],
               private: [config: config],
               usage: true
             )

    assert_receive {:vxpipe_speech,
                    %Event{session: ^session, kind: :ready, readiness: :initialized} = ready},
                   5_000

    assert :ok = Session.ack(session, ready)
    assert {:ok, descriptor} = Session.describe(session)
    assert descriptor.format.sample_rate == 24_000

    assert descriptor.usage_identity == %{
             provider: provider,
             model: model,
             provenance: :locally_measured
           }

    Vxpipe.CallEngine.LiveTTSCancellation.check(session)

    phrase = "Hola, buenos días."
    assert {:ok, %{ref: request} = playback} = Session.speak(session, phrase)
    deadline = System.monotonic_time(:millisecond) + 30_000
    {bytes, usage} = await_completion(session, request, deadline, 0)
    assert bytes > 0
    assert usage.session == session
    assert usage.request_ref == request
    assert usage.generated_bytes == bytes
    assert usage.input_characters == String.length(phrase)
    assert usage.generation == :completed
    assert usage.usage_identity == descriptor.usage_identity
    assert :ok = Session.settle_output(session, playback, div(bytes, 48))

    assert :ok = Session.close(session)
    usage
  end

  defp await_completion(session, request, deadline, bytes) do
    remaining = deadline - System.monotonic_time(:millisecond)
    assert remaining > 0, "Gemini synthesis exceeded its deadline"

    receive do
      {:vxpipe_speech_audio,
       %Audio{session: ^session, request_ref: ^request, payload: pcm} = audio} ->
        assert byte_size(pcm) > 0 and rem(byte_size(pcm), 2) == 0

        assert bytes + byte_size(pcm) <= 24_000 * 2 * 10,
               "short phrase exceeded ten seconds of PCM"

        assert :ok = Session.validate_audio(session, audio)
        assert :ok = Session.ack_audio(session, audio)
        await_completion(session, request, deadline, bytes + byte_size(pcm))

      {:vxpipe_speech,
       %Event{session: ^session, request_ref: ^request, kind: :input_submitted} = event} ->
        assert :ok = Session.ack(session, event)
        await_completion(session, request, deadline, bytes)

      {:vxpipe_speech, %Event{session: ^session, request_ref: ^request, kind: :completed} = event} ->
        assert :ok = Session.ack(session, event)
        {bytes, event.usage}

      {:vxpipe_speech_closed, ^session, _reason} ->
        flunk("Gemini session closed before synthesis completion")
    after
      remaining -> flunk("Gemini synthesis did not complete")
    end
  end
end
