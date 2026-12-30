defmodule Vxpipe.Providers.FishAudio.RealtimeSessionTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Speech.{CapabilityTree, Event, Session}
  alias Vxpipe.CallEngine.TestElevenLabsRealtimeTransport, as: Wire
  alias Vxpipe.Providers.FishAudio.{Realtime, RealtimeSession}

  @model "realtime-1-mini"
  @voice "2321552f1b0d4120b89e59a108bfa9d7"
  @tool %{
    "name" => "ping",
    "description" => "Ping",
    "parametersJsonSchema" => %{"type" => "object"}
  }

  test "the descriptor and handshake agree on narrow input and full output rates" do
    assert {:ok, descriptor} = RealtimeSession.configure([])
    assert descriptor.input_format.sample_rate == 16_000
    assert descriptor.format.sample_rate == 24_000
  end

  test "the model-scoped socket can omit the selected model in both handshake events" do
    created = %{"type" => "realtime", "id" => "initial", "audio" => %{}}
    encode = fn session -> JSON.encode!(%{"type" => "session.created", "session" => session}) end
    assert {:ok, :configure} = Realtime.decode(encode.(created))

    for invalid <- [
          %{},
          Map.put(created, "model", "other"),
          Map.put(created, "model", nil),
          Map.put(created, "type", "transcription"),
          Map.delete(created, "id")
        ] do
      assert {:error, :invalid_message} = Realtime.decode(encode.(invalid))
    end

    {:ok, config} = Realtime.new(api_key: "synthetic")
    ack = Realtime.session(config)
    assert Realtime.acknowledged?(config, ack)
    refute Realtime.acknowledged?(config, Map.put(ack, "model", "other"))
    refute Realtime.acknowledged?(config, Map.put(ack, "output_modalities", ["text"]))
    refute Realtime.acknowledged?(config, put_in(ack, ["audio", "input", "transcription"], nil))
  end

  test "a normalized locale is acknowledged only when it preserves Fish speech rules" do
    for {locale, spoken, hint} <- [
          {"de-DE", "de", "de"},
          {"es-MX", "es-MX", "es"},
          {"zh-TW", "zh-TW", "zh"}
        ] do
      {:ok, config} = Realtime.new(api_key: "synthetic-key", language: locale)
      actual = Realtime.session(config) |> put_in(["fish", "language"], spoken)
      assert Realtime.acknowledged?(config, actual)
      assert get_in(actual, ["audio", "input", "transcription", "language"]) == hint
      refute Realtime.acknowledged?(config, put_in(actual, ["fish", "language"], "fr"))
    end
  end

  test "connect directly and wait for effective settings before admitting PCM" do
    {session, wire, update, config} = begin_session()
    assert {:ok, connection} = Realtime.connect(config, [])
    assert connection.url == "wss://api.fish.audio/v1/realtime?model=realtime-1-mini"
    assert connection.headers == [{"authorization", "Bearer synthetic-key"}]
    refute inspect({config, connection}) =~ "synthetic-key"

    assert %{
             "instructions" => "Speak briefly.",
             "tools" => [%{"type" => "function", "name" => "ping"}],
             "fish" => %{"language" => "es-MX", "clock" => "wall"},
             "audio" => %{
               "input" => %{
                 "transcription" => %{"language" => "es"},
                 "turn_detection" => %{"type" => "semantic_vad", "create_response" => true},
                 "format" => %{"type" => "audio/pcm", "rate" => 16_000}
               },
               "output" => %{
                 "voice" => @voice,
                 "format" => %{"type" => "audio/pcm", "rate" => 24_000}
               }
             }
           } = update

    confirm(session, wire, update)
    context = make_ref()
    part = :binary.copy(<<0, 0>>, 160)
    assert :ok = Session.push_audio(session, part, response_context: context)
    refute_received {:realtime_sent, ^wire, _}
    assert :ok = Session.push_audio(session, part, response_context: context)

    assert_receive {:realtime_sent, ^wire,
                    %{"type" => "input_audio_buffer.append", "audio" => encoded}}

    assert Base.decode64!(encoded) == part <> part
  end

  @tag :fish_protocol_timeout
  test "a Duplex Converse greeting never acknowledges the Realtime socket before setup expires" do
    {session, wire, _, _} = begin_session()
    monitor = Process.monitor(wire)

    send_event(session, wire, "session.started", %{
      "audio" => %{
        "encoding" => "pcm_s16le",
        "sample_rate" => 16_000,
        "output_sample_rate" => 24_000
      },
      "limits" => %{
        "max_session_s" => 1800,
        "idle_s" => 30,
        "max_text_bytes" => 4096,
        "max_message_bytes" => 131_072
      }
    })

    assert {:error, :not_ready} =
             Session.push_audio(session, <<0, 0>>, response_context: make_ref())

    send(Session.provider(session), :setup_timeout)
    assert_receive {:vxpipe_speech_closed, ^session, _}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^wire, _}, 1_000
    refute_received {:vxpipe_speech, %Event{session: ^session, kind: :ready}}
    refute_received {:realtime_wire, _}
  end

  test "reject a silently ignored setting or unexpected acknowledgement" do
    for {field, value} <- [
          {["audio", "output", "voice"], "ignored"},
          {["audio", "input", "turn_detection"], nil},
          {["audio", "input", "transcription"], nil},
          {["fish", "language"], "auto"},
          {["tools"], []},
          {["model"], "other"}
        ] do
      {session, wire, update, _} = begin_session()

      Wire.deliver(wire, %{"type" => "session.updated", "session" => put_in(update, field, value)})

      assert_receive {:vxpipe_speech_closed, ^session, _}, 1000
      refute_received {:vxpipe_speech, %Event{session: ^session, kind: :ready}}
    end
  end

  test "only commit closes the caller turn, with a late, empty or failed transcription" do
    for text <- ["Hello", "", nil] do
      {session, wire} = start_session()
      context = make_ref()

      assert :ok =
               Session.push_audio(session, :binary.copy(<<1, 0>>, 320), response_context: context)

      send_event(session, wire, "input_audio_buffer.speech_started", %{"item_id" => "caller"})
      caller = event(session, :speech_started)
      send_event(session, wire, "input_audio_buffer.speech_stopped", %{"item_id" => "caller"})
      refute_received {:vxpipe_speech, %Event{session: ^session, kind: :turn_ended}}
      send_event(session, wire, "input_audio_buffer.committed", %{"item_id" => "caller"})
      created(session, wire, "answer")

      send_event(session, wire, "response.output_audio.delta", %{
        "response_id" => "answer",
        "delta" => "AQA="
      })

      assert event(session, :response_started).response_context == context
      suffix = if text, do: "completed", else: "failed"

      send_event(session, wire, "conversation.item.input_audio_transcription." <> suffix, %{
        "item_id" => "caller",
        "transcript" => text
      })

      assert event(session, :input_transcript).turn_ref == caller.turn_ref
      ended = event(session, :turn_ended)
      assert ended.turn_ref == caller.turn_ref
      assert ended.text == (text || "")
      refute_received {:realtime_sent, ^wire, %{"type" => "response.create"}}
    end
  end

  test "automatic tool continuation waits for every result and never asks for a second answer" do
    {session, wire} = start_session()
    context = make_ref()
    assert :ok = Session.push_text(session, "Hello", response_context: context)
    event(session, :input_submitted)
    assert_receive {:realtime_sent, ^wire, %{"type" => "response.create"}}
    created(session, wire, "first")

    for {id, next, ids} <- [{"first", "second", ["one", "two"]}, {"second", "third", ["three"]}] do
      calls =
        for call <- ids do
          send_event(session, wire, "response.function_call_arguments.done", %{
            "response_id" => id,
            "call_id" => call,
            "name" => "ping",
            "arguments" => "{}"
          })

          {call, event(session, :tool_call).call_ref}
        end

      send_event(session, wire, "response.done", %{
        "response" => %{"id" => id, "status" => "completed"}
      })

      for {call, ref} <- calls do
        assert :ok =
                 Session.send_tool_result(session, ref, %{"ok" => true},
                   response_context: context
                 )

        assert_receive {:realtime_sent, ^wire,
                        %{
                          "type" => "conversation.item.create",
                          "item" => %{"type" => "function_call_output", "call_id" => ^call}
                        }}

        assert {:error, :stale_request} =
                 Session.send_tool_result(session, ref, %{}, response_context: context)

        refute_received {:realtime_sent, ^wire, %{"type" => "response.create"}}
      end

      created(session, wire, next)
    end

    send_event(session, wire, "response.output_audio.delta", %{
      "response_id" => "third",
      "delta" => "AQA="
    })

    assert event(session, :response_started).response_context == context
  end

  test "a caller commit can overlap a pending automatic continuation" do
    {session, wire, _turn} = pending_continuation()
    send_event(session, wire, "input_audio_buffer.speech_started", %{"item_id" => "caller"})
    event(session, :speech_started)
    send_event(session, wire, "input_audio_buffer.committed", %{"item_id" => "caller"})

    send_event(session, wire, "conversation.item.input_audio_transcription.completed", %{
      "item_id" => "caller",
      "transcript" => "Hello"
    })

    event(session, :input_transcript)
    assert event(session, :turn_ended).text == "Hello"
    created(session, wire, "continuation")

    send_event(session, wire, "response.output_audio.delta", %{
      "response_id" => "continuation",
      "delta" => "AQA="
    })

    assert is_reference(event(session, :response_started).turn_ref)
  end

  test "interrupting before or after automatic response creation fences future work" do
    for created? <- [true, false] do
      {session, wire, turn} = pending_continuation()
      if created?, do: created(session, wire, "late")
      assert :ok = RealtimeSession.interrupt(Session.provider(session), turn)
      unless created?, do: created(session, wire, "late")

      assert_receive {:realtime_sent, ^wire,
                      %{"type" => "response.cancel", "response_id" => "late"}}

      send_event(session, wire, "response.output_audio.delta", %{
        "response_id" => "late",
        "delta" => "AQA="
      })

      send_event(session, wire, "response.function_call_arguments.done", %{
        "response_id" => "late",
        "call_id" => "late_tool",
        "name" => "ping",
        "arguments" => "{}"
      })

      refute_received {:vxpipe_speech, %Event{kind: :tool_call}}
      refute_received {:vxpipe_speech, %Event{kind: :response_started}}

      send_event(session, wire, "response.done", %{
        "response" => %{"id" => "late", "status" => "cancelled"}
      })
    end
  end

  test "a commit during active speech gets no automatic response and leaves the next caller free" do
    {session, wire} = start_session()
    context = make_ref()
    :ok = Session.begin_opening(session, :generated, response_context: context)
    event(session, :input_submitted)
    assert_receive {:realtime_sent, ^wire, %{"type" => "response.create"}}
    created(session, wire, "greeting")

    send_event(session, wire, "response.output_audio.delta", %{
      "response_id" => "greeting",
      "delta" => "AQA="
    })

    turn = event(session, :response_started).turn_ref

    for id <- ["overlap", "after"] do
      :ok = Session.push_audio(session, :binary.copy(<<1, 0>>, 320), response_context: context)
      send_event(session, wire, "input_audio_buffer.speech_started", %{"item_id" => id})
      event(session, :speech_started)
      send_event(session, wire, "input_audio_buffer.committed", %{"item_id" => id})

      if id == "overlap" do
        assert :ok = RealtimeSession.interrupt(Session.provider(session), turn)
        assert_receive {:realtime_sent, ^wire, %{"type" => "response.cancel"}}

        send_event(session, wire, "response.done", %{
          "response" => %{"id" => "greeting", "status" => "cancelled"}
        })
      end

      send_event(session, wire, "conversation.item.input_audio_transcription.completed", %{
        "item_id" => id,
        "transcript" => id
      })

      event(session, :input_transcript)
      assert event(session, :turn_ended).text == id
    end

    created(session, wire, "next")

    send_event(session, wire, "response.output_audio.delta", %{
      "response_id" => "next",
      "delta" => "AQA="
    })

    assert event(session, :response_started).response_context == context
  end

  test "a completed child with a pending tool still belongs to the interrupted speech" do
    {session, wire, turn} = pending_continuation()
    created(session, wire, "child")

    send_event(session, wire, "response.function_call_arguments.done", %{
      "response_id" => "child",
      "call_id" => "next",
      "name" => "ping",
      "arguments" => "{}"
    })

    tool = event(session, :tool_call)

    send_event(session, wire, "response.done", %{
      "response" => %{"id" => "child", "status" => "completed"}
    })

    assert :ok = RealtimeSession.interrupt(Session.provider(session), turn)
    assert event(session, :tool_cancelled).call_ref == tool.call_ref

    assert {:error, :stale_request} =
             Session.send_tool_result(session, tool.call_ref, %{},
               response_context: tool.response_context
             )

    refute_received {:realtime_sent, ^wire, %{"type" => "conversation.item.create"}}
  end

  test "a call id cannot be reissued in another response" do
    {session, wire, _turn} = pending_continuation()
    created(session, wire, "replay")

    Wire.deliver(wire, %{
      "type" => "response.function_call_arguments.done",
      "response_id" => "replay",
      "call_id" => "action",
      "name" => "ping",
      "arguments" => "{}"
    })

    assert_receive {:vxpipe_speech_closed, ^session, _}, 1000
    refute_received {:vxpipe_speech, %Event{kind: :tool_call}}
  end

  defp pending_continuation do
    {session, wire} = start_session()
    context = make_ref()
    :ok = Session.begin_opening(session, :generated, response_context: context)
    event(session, :input_submitted)
    assert_receive {:realtime_sent, ^wire, %{"type" => "response.create"}}
    created(session, wire, "initial")

    send_event(session, wire, "response.output_audio.delta", %{
      "response_id" => "initial",
      "delta" => "AQA="
    })

    turn = event(session, :response_started).turn_ref

    send_event(session, wire, "response.function_call_arguments.done", %{
      "response_id" => "initial",
      "call_id" => "action",
      "name" => "ping",
      "arguments" => "{}"
    })

    ref = event(session, :tool_call).call_ref

    send_event(session, wire, "response.done", %{
      "response" => %{"id" => "initial", "status" => "completed"}
    })

    :ok = Session.send_tool_result(session, ref, %{}, response_context: context)
    assert_receive {:realtime_sent, ^wire, %{"type" => "conversation.item.create"}}
    {session, wire, turn}
  end

  test "a typed turn cannot race an automatic tool continuation" do
    {session, wire} = start_session()
    context = make_ref()
    :ok = Session.begin_opening(session, :generated, response_context: context)
    event(session, :input_submitted)
    assert_receive {:realtime_sent, ^wire, %{"type" => "response.create"}}
    created(session, wire, "first")
    assert {:error, :busy} = Session.push_text(session, "too early", response_context: context)

    send_event(session, wire, "response.function_call_arguments.done", %{
      "response_id" => "first",
      "call_id" => "pending",
      "name" => "ping",
      "arguments" => "{}"
    })

    ref = event(session, :tool_call).call_ref

    send_event(session, wire, "response.done", %{
      "response" => %{"id" => "first", "status" => "completed"}
    })

    assert {:error, :busy} = Session.push_text(session, "waiting", response_context: context)
    refute_received {:realtime_sent, ^wire, %{"type" => "conversation.item.create"}}
    assert :ok = Session.send_tool_result(session, ref, %{}, response_context: context)
    assert {:error, :busy} = Session.push_text(session, "not yet", response_context: context)
    created(session, wire, "second")

    send_event(session, wire, "response.done", %{
      "response" => %{"id" => "second", "status" => "completed"}
    })

    assert :ok = Session.push_text(session, "now", response_context: context)
    assert_receive {:realtime_sent, ^wire, %{"type" => "response.create"}}
  end

  test "an unanswered tool cannot keep a session open beyond the provider deadline" do
    {session, wire} = start_session()
    provider = Session.provider(session)
    :ok = Session.begin_opening(session, :generated, response_context: make_ref())
    event(session, :input_submitted)
    assert_receive {:realtime_sent, ^wire, %{"type" => "response.create"}}
    created(session, wire, "first")

    send_event(session, wire, "response.function_call_arguments.done", %{
      "response_id" => "first",
      "call_id" => "pending",
      "name" => "ping",
      "arguments" => "{}"
    })

    ref = event(session, :tool_call).call_ref

    send_event(session, wire, "response.done", %{
      "response" => %{"id" => "first", "status" => "completed"}
    })

    key = {:tool, ref}
    assert %{^key => deadline} = :sys.get_state(provider).deadlines
    send(provider, {:realtime_timeout, key, deadline.ref})
    assert_receive {:vxpipe_speech_closed, ^session, _}, 1000
    refute_received {:realtime_sent, ^wire, %{"type" => "response.create"}}
  end

  test "an early transcript waits for PCM, then cancellation discards queued and late samples" do
    {session, wire} = start_session()
    context = make_ref()
    :ok = Session.begin_opening(session, {:fixed, "Welcome"}, response_context: context)
    event(session, :input_submitted)
    assert_receive {:realtime_sent, ^wire, %{"type" => "response.create"}}
    created(session, wire, "hello")

    send_event(session, wire, "response.output_audio_transcript.done", %{
      "response_id" => "hello",
      "transcript" => "Welcome"
    })

    refute_received {:vxpipe_speech, %Event{kind: :response_started}}
    chunk = %{"response_id" => "hello", "delta" => "AQA="}
    for _ <- 1..2, do: send_event(session, wire, "response.output_audio.delta", chunk)
    turn = event(session, :response_started).turn_ref
    assert {:ok, output} = Session.admit_output(session, turn)
    assert event(session, :output_transcript).text == "Welcome"
    assert_receive {:vxpipe_speech_audio, audio}
    assert :ok = RealtimeSession.interrupt(Session.provider(session), turn)
    assert_receive {:realtime_sent, ^wire, %{"type" => "response.cancel"}}
    send_event(session, wire, "response.output_audio.delta", chunk)

    send_event(session, wire, "response.done", %{
      "response" => %{"id" => "hello", "status" => "cancelled"}
    })

    assert event(session, :interrupted).turn_ref == turn
    :ok = Session.ack_audio(session, audio)
    assert event(session, :output_completed).turn_ref == turn
    assert :ok = Session.settle_output(session, output, 0)
    refute_received {:vxpipe_speech_audio, _}
    assert :ok = Session.push_text(session, "Next", response_context: context)
    event(session, :input_submitted)
    assert_receive {:realtime_sent, ^wire, %{"type" => "response.create"}}
    created(session, wire, "next")
    send_event(session, wire, "response.output_audio.delta", %{chunk | "response_id" => "next"})
    refute event(session, :response_started).turn_ref == turn
  end

  test "capacity and turn detection failures close without leaking provider details or retrying" do
    for code <- ["atd_unavailable", "no_free_session", "quota_exhausted"] do
      {session, wire} = start_session()

      Wire.deliver(wire, %{
        "type" => "error",
        "error" => %{"code" => code, "message" => "private"}
      })

      assert_receive {:vxpipe_speech_closed, ^session, reason}, 1000
      refute inspect(reason) =~ "private"
      refute_received {:realtime_wire, _}
    end
  end

  test "a failed response or lost socket cannot resume without conversation history" do
    for reason <- [:closed, :failed] do
      {session, wire} = start_session()
      :ok = Session.begin_opening(session, :generated, response_context: make_ref())
      event(session, :input_submitted)
      assert_receive {:realtime_sent, ^wire, %{"type" => "response.create"}}
      created(session, wire, "one")

      case reason do
        :closed ->
          Wire.close(wire)

        :failed ->
          Wire.deliver(wire, %{
            "type" => "response.done",
            "response" => %{"id" => "one", "status" => "failed"}
          })
      end

      assert_receive {:vxpipe_speech_closed, ^session, _}, 1000
      refute_received {:realtime_wire, _}
    end
  end

  defp created(session, wire, id),
    do: send_event(session, wire, "response.created", %{"response" => %{"id" => id}})

  defp start_session do
    {session, wire, update, _} = begin_session()
    confirm(session, wire, update)
    {session, wire}
  end

  defp confirm(session, wire, update) do
    send_event(session, wire, "session.updated", %{"session" => Map.put(update, "model", @model)})
    event(session, :ready)
  end

  defp begin_session do
    scope =
      start_supervised!(Supervisor.child_spec({CapabilityTree, owner: self()}, id: make_ref()))

    options = [model: @model, voice: @voice, language: "es-MX"]

    assert {:ok, config} =
             Realtime.new(
               options ++
                 [api_key: "synthetic-key", system_prompt: "Speak briefly.", tools: [@tool]]
             )

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(scope),
               provider: RealtimeSession,
               options: options,
               private: [config: config, wire_module: Wire, wire_options: [observer: self()]],
               owner: self()
             )

    assert_receive {:realtime_wire, wire}, 5000

    send_event(session, wire, "session.created", %{
      "session" => %{"id" => "initial", "type" => "realtime", "audio" => %{}, "model" => @model}
    })

    assert_receive {:realtime_sent, ^wire, %{"type" => "session.update", "session" => update}},
                   1000

    refute_received {:vxpipe_speech, %Event{session: ^session, kind: :ready}}
    {session, wire, update, config}
  end

  defp send_event(session, wire, kind, message) do
    :ok = Wire.deliver(wire, Map.put(message, "type", kind))
    _ = :sys.get_state(Session.provider(session))
    :ok
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 1000
    assert :ok = Session.ack(session, event)
    event
  end
end
