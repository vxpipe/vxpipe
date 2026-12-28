defmodule Vxpipe.Providers.FishAudio.LiveSessionTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, Event, Session}
  alias Vxpipe.Providers.FishAudio.{Live, LiveSession}
  alias Vxpipe.CallEngine.TestFishLiveWire, as: Wire

  test "only a committed turn creates caller evidence, with continuous input through LLM work" do
    {session, wire, context} = start_live()
    pcm = :binary.copy(<<1, 0>>, 320)
    assert :ok = Session.push_audio(session, pcm, response_context: context)

    assert_receive {:live_sent, ^wire, %{"type" => "audio", "data" => %Msgpax.Bin{data: ^pcm}}},
                   1000

    silence = :binary.copy(<<0, 0>>, 320)

    assert_receive {:live_sent, ^wire,
                    %{"type" => "audio", "data" => %Msgpax.Bin{data: ^silence}}},
                   1000

    for type <- ~w(turn.eager turn.interim turn.resumed turn.dropped turn.backchannel) do
      deliver(session, wire, %{"type" => type, "turn_id" => type, "text" => "private"})
    end

    refute_received {:vxpipe_speech, %Event{kind: :turn_ended}}
    refute_received {:live_sent, ^wire, %{"type" => "reply.text"}}
    deliver(session, wire, %{"type" => "turn.speech_started", "turn_id" => "a"})
    turn = event(session, :speech_started).turn_ref
    packet = %{"type" => "turn.committed", "turn_id" => "a", "kind" => "turn", "text" => "Hello"}
    deliver(session, wire, packet)
    assert event(session, :input_transcript).text == "Hello"
    assert event(session, :turn_ended).turn_ref == turn
    deliver(session, wire, packet)
    refute_received {:vxpipe_speech, %Event{kind: :turn_ended}}
    refute_received {:live_sent, ^wire, %{"type" => "reply.text"}}

    assert {:error, :unsupported_operation} =
             Session.push_text(session, "untrusted", response_context: context)
  end

  test "authorized speaker commands use a fresh wire identity and one last marker, then await credit" do
    {session, wire, context} = start_live()
    reply = make_ref()
    assert :ok = Session.reply(session, {:speak, reply, "Welcome"}, response_context: context)

    assert_receive {:live_sent, ^wire,
                    %{
                      "type" => "reply.text",
                      "reply_id" => id,
                      "text" => "Welcome",
                      "last" => false
                    } = frame}

    refute Map.has_key?(frame, "for")
    assert :ok = Session.reply(session, {:finish, reply}, response_context: context)

    assert_receive {:live_sent, ^wire,
                    %{"type" => "reply.text", "reply_id" => ^id, "last" => true}}

    assert {:error, :stale_request} =
             Session.reply(session, {:finish, reply}, response_context: context)

    deliver(session, wire, %{"type" => "reply.started", "reply_id" => id, "at_ms" => 500})
    started = event(session, :response_started)
    assert started.turn_ref == reply and started.response_context == context
    pcm = :binary.copy(<<1, 0>>, 480)
    deliver(session, wire, %{"type" => "audio", "data" => Msgpax.Bin.new(pcm)})
    refute_received {:vxpipe_speech_audio, _}
    assert {:ok, output} = Session.admit_output(session, reply)
    assert_receive {:vxpipe_speech_audio, %{payload: ^pcm} = audio}

    deliver(session, wire, %{
      "type" => "reply.done",
      "status" => "completed",
      "reply_id" => id,
      "heard_text" => "Welcome",
      "basis" => "aligned",
      "audio_end_ms" => 520
    })

    transcript = event(session, :output_transcript)
    assert transcript.text == "Welcome" and transcript.audio_end_ms == 20
    refute_received {:vxpipe_speech, %Event{kind: :output_completed}}
    assert :ok = Session.ack_audio(session, audio)
    assert event(session, :output_completed).turn_ref == reply
    assert :ok = Session.settle_output(session, output, 20)
    assert :ok = Session.reply(session, {:speak, make_ref(), "Next"}, response_context: context)
    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "reply_id" => other}}
    refute id == other
  end

  test "an unaligned completion before cancellation requires even the queued audio to play" do
    {session, wire, context} = start_live()
    reply = make_ref()
    assert :ok = Session.reply(session, {:speak, reply, "Pong"}, response_context: context)
    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "reply_id" => id}}
    assert :ok = Session.reply(session, {:finish, reply}, response_context: context)
    deliver(session, wire, %{"type" => "reply.started", "reply_id" => id, "at_ms" => 500})
    event(session, :response_started)
    assert {:ok, _output} = Session.admit_output(session, reply)

    deliver(session, wire, %{
      "type" => "audio",
      "data" => Msgpax.Bin.new(:binary.copy(<<1, 0>>, 480))
    })

    assert_receive {:vxpipe_speech_audio, audio}

    deliver(session, wire, %{
      "type" => "audio",
      "data" => Msgpax.Bin.new(:binary.copy(<<1, 0>>, 480))
    })

    deliver(session, wire, %{
      "type" => "reply.done",
      "status" => "completed",
      "reply_id" => id,
      "heard_text" => "Pong",
      "basis" => "estimated",
      "audio_end_ms" => 520
    })

    transcript = event(session, :output_transcript)
    assert transcript.text == "Pong"
    assert transcript.audio_end_ms == 40
    assert :ok = Session.reply(session, {:cancel, reply}, response_context: context)
    refute_received {:vxpipe_speech, %Event{kind: :output_completed}}
    assert :ok = Session.ack_audio(session, audio)
    assert event(session, :output_completed).turn_ref == reply
    refute_received {:vxpipe_speech_audio, _}
  end

  test "two interruption phases fence late text and audio, then settle a single receipt" do
    {session, wire, context} = start_live()
    reply = make_ref()
    assert :ok = Session.reply(session, {:speak, reply, "One. Two."}, response_context: context)
    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "reply_id" => id}}
    deliver(session, wire, %{"type" => "reply.started", "reply_id" => id, "at_ms" => 200})
    event(session, :response_started)
    assert {:ok, output} = Session.admit_output(session, reply)

    deliver(session, wire, %{
      "type" => "audio",
      "data" => Msgpax.Bin.new(:binary.copy(<<1, 0>>, 480))
    })

    assert_receive {:vxpipe_speech_audio, audio}
    :ok = Session.ack_audio(session, audio)

    for final <- [false, true] do
      deliver(session, wire, %{"type" => "reply.interrupted", "reply_id" => id, "final" => final})
    end

    assert event(session, :interrupted).turn_ref == reply
    refute_received {:vxpipe_speech, %Event{kind: :interrupted}}

    assert {:error, :stale_request} =
             Session.reply(session, {:speak, reply, "late"}, response_context: context)

    deliver(session, wire, %{"type" => "audio", "data" => Msgpax.Bin.new(<<1, 0>>)})

    packet = %{
      "type" => "reply.done",
      "status" => "interrupted",
      "reply_id" => id,
      "heard_text" => "One.",
      "unheard_text" => " Two.",
      "basis" => "aligned",
      "audio_end_ms" => 220
    }

    deliver(session, wire, packet)
    assert event(session, :output_transcript).text == "One."
    assert event(session, :output_completed).turn_ref == reply
    assert :ok = Session.settle_output(session, output, 20)
    deliver(session, wire, packet)
    refute_received {:vxpipe_speech_audio, _}
    refute_received {:vxpipe_speech, %Event{kind: :output_completed}}
  end

  test "a hold retires caller input across pause and resume, while the audio clock continues" do
    {session, wire, _} = start_live()
    assert :ok = Session.set_input_hold(session, true)
    assert_receive {:live_sent, ^wire, %{"type" => "listen.pause"}}

    held = %{
      "type" => "turn.committed",
      "turn_id" => "held",
      "kind" => "turn",
      "text" => "private"
    }

    deliver(session, wire, held)
    assert_receive {:live_sent, ^wire, %{"type" => "audio"}}, 1000
    assert :ok = Session.set_input_hold(session, false)
    assert_receive {:live_sent, ^wire, %{"type" => "listen.resume"}}
    deliver(session, wire, held)
    deliver(session, wire, %{held | "turn_id" => "fresh", "text" => "New"})
    event(session, :speech_started)
    assert event(session, :input_transcript).text == "New"
    assert event(session, :turn_ended).text == "New"
  end

  test "an open turn cannot cross the hold boundary" do
    {session, wire, _} = start_live()
    deliver(session, wire, %{"type" => "turn.speech_started", "turn_id" => "old"})
    event(session, :speech_started)
    assert :ok = Session.set_input_hold(session, true)
    assert :ok = Session.set_input_hold(session, false)

    deliver(session, wire, %{
      "type" => "turn.committed",
      "turn_id" => "old",
      "kind" => "turn",
      "text" => "private"
    })

    assert event(session, :input_transcript).text == ""
    assert event(session, :turn_ended).text == ""
  end

  for status <- ["interrupted", "completed"] do
    test "cancellation discards queued speech when the #{status} receipt arrives first" do
      buffered_cancel(unquote(status))
    end
  end

  defp buffered_cancel(status) do
    {session, wire, context} = start_live()
    reply = make_ref()
    assert :ok = Session.reply(session, {:speak, reply, "Hello"}, response_context: context)
    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "reply_id" => id}}
    assert :ok = Session.reply(session, {:finish, reply}, response_context: context)
    deliver(session, wire, %{"type" => "reply.started", "reply_id" => id, "at_ms" => 100})
    event(session, :response_started)
    assert {:ok, output} = Session.admit_output(session, reply)

    for _ <- 1..2,
        do:
          deliver(session, wire, %{
            "type" => "audio",
            "data" => Msgpax.Bin.new(:binary.copy(<<1, 0>>, 480))
          })

    assert_receive {:vxpipe_speech_audio, audio}

    deliver(session, wire, %{
      "type" => "reply.done",
      "status" => status,
      "reply_id" => id,
      "heard_text" => "Hello",
      "basis" => "aligned",
      "audio_end_ms" => 140
    })

    if status == "interrupted", do: event(session, :interrupted)
    event(session, :output_transcript)
    deliver(session, wire, %{"type" => "reply.interrupted", "reply_id" => id, "final" => true})

    if status == "completed",
      do: assert(:ok == Session.reply(session, {:cancel, reply}, response_context: context))

    refute_received {:vxpipe_speech, %Event{kind: :interrupted}}
    assert :ok = Session.ack_audio(session, audio)
    assert event(session, :output_completed).turn_ref == reply
    refute_received {:vxpipe_speech_audio, _}
    refute_received {:live_sent, ^wire, %{"type" => "reply.cancel"}}
    assert :ok = Session.settle_output(session, output, 20)
  end

  test "a committed sound needs an explicit caller kind" do
    {session, wire, _} = start_live()

    deliver(session, wire, %{
      "type" => "turn.committed",
      "turn_id" => "unknown",
      "text" => "private"
    })

    deliver(session, wire, %{
      "type" => "turn.committed",
      "turn_id" => "fresh",
      "kind" => "turn",
      "text" => "New"
    })

    event(session, :speech_started)
    assert event(session, :input_transcript).text == "New"
  end

  test "ended sounds release the input slot and a later classified turn can still commit" do
    {session, wire, _} = start_live()

    for i <- 1..18 do
      id = Integer.to_string(i)
      deliver(session, wire, %{"type" => "turn.speech_started", "turn_id" => id})
      event(session, :speech_started)
      deliver(session, wire, %{"type" => "turn.speech_ended", "turn_id" => id})
      assert event(session, :input_transcript).text == ""
      assert event(session, :turn_ended).text == ""
    end

    deliver(session, wire, %{
      "type" => "turn.committed",
      "turn_id" => "18",
      "kind" => "turn",
      "text" => "Hi"
    })

    event(session, :speech_started)
    assert event(session, :input_transcript).text == "Hi"
  end

  for status <- ["cancelled", "completed"] do
    test "one unplayed outcome when cancellation precedes a #{status} receipt" do
      cancel_unstarted(unquote(status))
    end
  end

  defp cancel_unstarted(status) do
    {session, wire, context} = start_live()
    reply = make_ref()
    assert :ok = Session.reply(session, {:speak, reply, "Hello"}, response_context: context)
    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "reply_id" => id}}

    assert :ok = Session.reply(session, {:finish, reply}, response_context: context)

    assert {:error, :stale_request} =
             Session.reply(session, {:cancel, reply}, response_context: make_ref())

    assert :ok = Session.reply(session, {:cancel, reply}, response_context: context)
    assert_receive {:live_sent, ^wire, %{"type" => "reply.cancel", "reply_id" => ^id}}
    deliver(session, wire, %{"type" => "reply.started", "reply_id" => id, "at_ms" => 40})
    deliver(session, wire, %{"type" => "reply.interrupted", "reply_id" => id, "final" => false})

    done = %{
      "type" => "reply.done",
      "reply_id" => id,
      "status" => status,
      "heard_text" => ""
    }

    deliver(session, wire, done)
    assert event(session, :interrupted).turn_ref == reply
    deliver(session, wire, done)
    refute_received {:vxpipe_speech, %Event{}}
    assert :ok = Session.reply(session, {:speak, make_ref(), "Next"}, response_context: context)
  end

  test "silence cannot extend a missing reply start indefinitely" do
    {session, wire, context} = start_live()
    pid = Session.provider(session)
    monitor = Process.monitor(pid)
    reply = make_ref()
    assert :ok = Session.reply(session, {:speak, reply, "Hello"}, response_context: context)
    send(pid, {:reply_timeout, make_ref(), :start})
    deliver(session, wire, %{"type" => "audio", "data" => Msgpax.Bin.new(<<0, 0>>)})
    send(pid, {:reply_timeout, reply, :start})
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 1000
  end

  test "a silent inbound socket expires even while microphone padding is sent" do
    {session, _wire, _} = start_live()
    pid = Session.provider(session)
    monitor = Process.monitor(pid)

    :sys.replace_state(pid, fn state ->
      %{state | last_packet: System.monotonic_time(:millisecond) - 30_001}
    end)

    assert_receive {:DOWN, ^monitor, :process, ^pid, {:shutdown, :session_failed}}, 1000
    refute_received {:live_wire, _}
  end

  test "an ending warning closes an idle session without starting a replacement" do
    {session, wire, _} = start_live()
    pid = Session.provider(session)
    monitor = Process.monitor(pid)
    Wire.deliver(wire, %{"type" => "session.ending"})
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 1000
    refute_received {:live_wire, _}
  end

  defp start_live do
    tree = start_supervised!({CapabilityTree, owner: self()})
    {:ok, config} = Live.new(api_key: "test-key")

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: LiveSession,
               options: [],
               private: [
                 config: config,
                 wire_module: Wire,
                 wire_options: [observer: self(), audio: true]
               ],
               owner: self()
             )

    assert_receive {:live_wire, wire}, 1000
    assert_receive {:live_sent, ^wire, %{"type" => "session.start"}}, 1000
    refute_received {:vxpipe_speech, %Event{kind: :ready}}

    deliver(session, wire, %{
      "type" => "session.started",
      "audio" => %{
        "encoding" => "pcm_s16le",
        "sample_rate" => 16000,
        "output_sample_rate" => 24000
      },
      "limits" => %{
        "max_session_s" => 1800,
        "idle_s" => 30,
        "max_text_bytes" => 4096,
        "max_message_bytes" => 131_072
      }
    })

    event(session, :ready)
    {session, wire, make_ref()}
  end

  defp deliver(session, wire, packet) do
    Wire.deliver(wire, packet)
    _ = :sys.get_state(Session.provider(session))
    :ok
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 1000
    assert :ok = Session.ack(session, event)
    event
  end
end
