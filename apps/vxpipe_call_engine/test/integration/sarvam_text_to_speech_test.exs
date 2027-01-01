defmodule Vxpipe.CallEngine.Integration.SarvamTextToSpeechTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine.LiveTTSProfile
  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, Session}
  alias Vxpipe.Providers.Sarvam.{TTS, TTSSession}

  @moduletag :live_providers
  @moduletag :live_sarvam
  @moduletag :capture_log
  @moduletag timeout: 60_000

  @tag :live_sarvam_tts_reuse
  test "an interrupted phrase and its follow-up share one Bulbul socket" do
    {config, options, descriptor} =
      LiveTTSProfile.prepare(:sarvam, TTS, TTSSession,
        api_key: System.fetch_env!("SARVAM_API_KEY")
      )

    tree = start_supervised!({CapabilityTree, owner: self()})

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: TTSSession,
               options: options,
               private: [config: config]
             )

    assert_receive {:vxpipe_speech,
                    %Event{session: ^session, kind: :ready, readiness: :initialized} = ready},
                   5_000

    assert :ok = Session.ack(session, ready)

    assert {:ok, ^descriptor} = Session.describe(session)

    wire = :sys.get_state(Session.provider(session)).wire
    assert is_pid(wire)
    Vxpipe.CallEngine.LiveTTSCancellation.check(session)
    assert :sys.get_state(Session.provider(session)).wire == wire

    assert {:ok, %{ref: request} = playback} = Session.speak(session, "Hello again.")
    deadline = System.monotonic_time(:millisecond) + 30_000
    bytes = await_completion(session, request, deadline, 0)
    assert bytes > 0
    assert :ok = Session.settle_output(session, playback, div(bytes, 48))
    assert :sys.get_state(Session.provider(session)).wire == wire
    assert :ok = Session.close(session)
  end

  defp await_completion(session, request, deadline, bytes) do
    remaining = deadline - System.monotonic_time(:millisecond)
    assert remaining > 0, "Sarvam synthesis exceeded its deadline"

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
        bytes

      {:vxpipe_speech_closed, ^session, _reason} ->
        flunk("Sarvam session closed before synthesis completion")
    after
      remaining -> flunk("Sarvam synthesis did not complete")
    end
  end
end
