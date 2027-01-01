defmodule Vxpipe.CallEngine.Integration.GoogleSTTRenewalTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine.Speech.{CapabilityTree, Event, Session}
  alias Vxpipe.Providers.Deepgram.LiveFixture
  alias Vxpipe.Providers.Google.{STT, STTSession}

  @moduletag :live_providers
  @moduletag :live_gemini
  @moduletag :capture_log
  @moduletag timeout: 45_000

  @tag :live_google_stt_renewal
  test "one answer on either side of forced renewal stays on its own turn" do
    # Read existing recordings before opening either socket. Never synthesize fixtures here.
    first = File.read!(LiveFixture.pcm_path())
    second = File.read!(LiveFixture.short_pcm_path()) <> :binary.copy(<<0>>, 48_000)
    {:ok, config} = STT.new(api_key: System.fetch_env!("GEMINI_API_KEY"))
    tree = start_supervised!({CapabilityTree, owner: self()})

    {:ok, session, :starting} =
      Session.start(CapabilityTree.scope(tree),
        provider: STTSession,
        options: STT.settings(config),
        private: [config: config],
        start_timeout: 15_000
      )

    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}, 15_000
    :ok = Session.ack(session, ready)
    provider = Session.provider(session)
    wire = :sys.get_state(provider).wire
    monitor = Process.monitor(wire)

    {a, first_text} = answer(session, first, {provider, wire})

    assert String.downcase(first_text) |> String.split(~r/[^a-z]+/, trim: true) ==
             ~w(the final word is telescope)

    assert_receive {:DOWN, ^monitor, :process, ^wire, :normal}, 2_000

    {b, second_text} = answer(session, second, nil)
    assert b != a
    assert String.downcase(second_text) |> String.split(~r/[^a-z]+/, trim: true) == ["yes"]
    assert :sys.get_state(provider).wire != wire
    assert :ok = Session.close(session)
    refute_received {:vxpipe_speech, %Event{session: ^session, kind: :ready}}
    refute_received {:vxpipe_speech, %Event{session: ^session, kind: :turn_ended}}
  end

  defp answer(session, pcm, renewal) do
    stream(session, pcm, nil, renewal, System.monotonic_time(:millisecond) + 10_000)
  end

  defp stream(session, pcm, turn, renewal, deadline) do
    bytes = min(byte_size(pcm), 3200)
    <<frame::binary-size(^bytes), rest::binary>> = pcm
    if bytes > 0, do: assert(:ok = Session.push_audio(session, frame))
    now = System.monotonic_time(:millisecond)

    wait_for_event(
      session,
      rest,
      turn,
      renewal,
      deadline,
      if(bytes > 0, do: now + div(bytes, 32), else: deadline)
    )
  end

  defp wait_for_event(session, rest, turn, renewal, deadline, next) do
    remaining = max(next - System.monotonic_time(:millisecond), 0)

    receive do
      {:vxpipe_speech, %Event{session: ^session, kind: :speech_started, turn_ref: ref} = event} ->
        assert is_nil(turn)
        :ok = Session.ack(session, event)

        if renewal do
          {provider, wire} = renewal
          send(provider, {:renew, wire})
        end

        wait_for_event(session, rest, ref, nil, deadline, next)

      {:vxpipe_speech, %Event{session: ^session, kind: :transcript, turn_ref: ^turn} = event} ->
        :ok = Session.ack(session, event)
        wait_for_event(session, rest, turn, renewal, deadline, next)

      {:vxpipe_speech, %Event{session: ^session, kind: :turn_ended, turn_ref: ^turn} = event}
      when is_reference(turn) ->
        :ok = Session.ack(session, event)
        {turn, event.text}

      {:vxpipe_speech, %Event{session: ^session, kind: kind}} ->
        flunk("unexpected transcription event #{kind}")

      {:vxpipe_speech_closed, ^session, _} ->
        flunk("transcription session closed early")
    after
      remaining ->
        assert System.monotonic_time(:millisecond) < deadline,
               "transcription did not finish in time"

        stream(session, rest, turn, renewal, deadline)
    end
  end
end
