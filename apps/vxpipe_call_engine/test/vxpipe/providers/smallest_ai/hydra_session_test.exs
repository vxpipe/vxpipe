defmodule Vxpipe.Providers.SmallestAI.HydraSessionTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, Event, Session}
  alias Vxpipe.Providers.SmallestAI.{Hydra, HydraSession}
  alias Vxpipe.CallEngine.TestHydraWire, as: Wire
  @pcm :binary.copy(<<1, 0>>, 320)

  test "Hydra determines the turn and a late barge-in still cuts after generation" do
    {session, wire, context} = ready()
    assert :ok = Session.push_audio(session, @pcm, response_context: context)

    assert_receive {:hydra_sent, ^wire,
                    %{"type" => "input_audio_buffer.append", "audio" => audio}}

    assert Base.decode64!(audio) == @pcm
    Wire.deliver(wire, %{type: "input_audio_buffer.speech_started", item_id: "one"})
    caller = event(session, :speech_started)
    Wire.deliver(wire, %{type: "input_audio_buffer.speech_stopped", item_id: "one"})
    assert event(session, :turn_ended).turn_ref == caller.turn_ref
    Wire.deliver(wire, %{type: "response.created", response: %{id: "a"}})
    delta(wire, "a")
    started = event(session, :response_started)
    assert started.response_context == context
    refute_received {:vxpipe_speech_audio, _}
    assert {:ok, output} = Session.admit_output(session, started.turn_ref)
    assert_receive {:vxpipe_speech_audio, %{payload: @pcm} = chunk}
    Wire.deliver(wire, %{type: "response.output_audio.done", response_id: "a"})
    Wire.deliver(wire, %{type: "response.done", response: %{id: "a", status: "completed"}})
    assert :ok = Session.push_audio(session, @pcm, response_context: context)
    refute_received {:vxpipe_speech, %Event{kind: :output_completed}}
    assert :ok = Session.ack_audio(session, chunk)
    assert event(session, :output_completed).request_ref == output.ref
    Wire.deliver(wire, %{type: "input_audio_buffer.speech_started", item_id: "two"})
    event(session, :speech_started)
    refute_received {:vxpipe_speech, %Event{kind: :interrupted}}
    Wire.deliver(wire, %{type: "response.barge_in", reason: "interrupted"})
    assert event(session, :interrupted).turn_ref == started.turn_ref
    delta(wire, "a")
    Wire.deliver(wire, %{type: "input_audio_buffer.speech_stopped", item_id: "two"})
    event(session, :turn_ended)
    refute_received {:vxpipe_speech_audio, _}
    refute_received {:vxpipe_speech, %Event{kind: :input_transcript}}
    refute_received {:vxpipe_speech, %Event{kind: :output_transcript}}
  end

  test "a cancelled response cannot stop or acknowledge its successor" do
    {session, wire, context} = ready()
    :ok = Session.push_audio(session, @pcm, response_context: context)
    Wire.deliver(wire, %{type: "response.created", response: %{id: "a"}})
    delta(wire, "a")
    first = event(session, :response_started)
    {:ok, out} = Session.admit_output(session, first.turn_ref)
    assert_receive {:vxpipe_speech_audio, audio}
    provider = Session.provider(session)
    assert :ok = HydraSession.interrupt(provider, first.turn_ref)
    assert_receive {:hydra_sent, ^wire, %{"type" => "response.cancel"}}
    :ok = Session.ack_audio(session, audio)
    event(session, :output_completed)
    :ok = Session.settle_output(session, out, 0)
    Wire.deliver(wire, %{type: "response.barge_in", reason: "client_cancelled"})
    Wire.deliver(wire, %{type: "response.done", response: %{id: "a", status: "cancelled"}})
    :ok = Session.push_audio(session, @pcm, response_context: context)
    Wire.deliver(wire, %{type: "response.created", response: %{id: "b"}})
    delta(wire, "b")
    second = event(session, :response_started)
    Wire.deliver(wire, %{type: "response.barge_in", response_id: "a", reason: "interrupted"})
    Wire.deliver(wire, %{type: "response.barge_in", reason: "client_cancelled"})
    _ = :sys.get_state(provider)
    refute_received {:vxpipe_speech, %Event{kind: :interrupted}}
    assert :ok = HydraSession.interrupt(provider, second.turn_ref)
    assert_receive {:hydra_sent, ^wire, %{"type" => "response.cancel"}}
    Wire.deliver(wire, %{type: "response.barge_in", response_id: "a", reason: "client_cancelled"})
    assert :sys.get_state(provider).cancelling == "b"
    Wire.deliver(wire, %{type: "response.barge_in", response_id: "b", reason: "client_cancelled"})
    assert :sys.get_state(provider).cancelling == nil
  end

  test "generation watches for silence across progress and hold, ignoring stale deadlines" do
    {session, wire, context} = ready()
    provider = Session.provider(session)
    turn = begin_reply(session, wire, context, "a")
    first = :sys.get_state(provider).generation_timer
    assert is_reference(first)
    delta(wire, "a")
    second = :sys.get_state(provider).generation_timer
    assert is_reference(second) and second != first
    send(provider, {:timeout, first, :generation})
    assert :ok = Session.set_input_hold(session, true)
    assert is_nil(:sys.get_state(provider).generation_timer)
    send(provider, {:timeout, second, :generation})
    assert :ok = Session.set_input_hold(session, false)
    resumed = :sys.get_state(provider).generation_timer
    assert is_reference(resumed) and resumed != second
    assert :sys.get_state(provider).reply.ref == turn.turn_ref
    send(provider, {:timeout, resumed, :generation})
    assert_receive {:vxpipe_speech_closed, ^session, _}, 1000
  end

  test "two parallel tool results resume one turn, in reverse order, without expiring during tools" do
    {session, wire, context} = ready()
    provider = Session.provider(session)
    :ok = Session.push_audio(session, @pcm, response_context: context)
    Wire.deliver(wire, %{type: "response.created", response: %{id: "a"}})
    timer = :sys.get_state(provider).generation_timer
    assert is_reference(timer)

    calls =
      for id <- ["x", "y"] do
        Wire.deliver(wire, %{
          type: "response.function_call_arguments.done",
          response_id: "a",
          name: "lookup",
          arguments: "{}",
          call_id: id
        })

        {id, event(session, :tool_call).call_ref}
      end

    assert is_nil(:sys.get_state(provider).generation_timer)
    send(provider, {:timeout, timer, :generation})

    for {id, ref} <- Enum.reverse(calls) do
      :ok = Session.send_tool_result(session, ref, %{"ok" => true}, response_context: context)

      assert_receive {:hydra_sent, ^wire,
                      %{"type" => "conversation.item.create", "item" => %{"call_id" => ^id}}}

      assert_receive {:hydra_sent, ^wire, %{"type" => "response.create"}}
    end

    assert is_reference(:sys.get_state(provider).generation_timer)
    delta(wire, "a")
    complete(session, wire, "a", event(session, :response_started))
  end

  test "a successful hold waits for provider acknowledgement" do
    owner = self()
    control = Task.async(fn -> HydraSession.set_input_hold(owner, true) end)
    assert_receive {:"$gen_call", from, {:hold, true}}, 1_000
    GenServer.reply(from, :ok)
    assert Task.await(control) == :ok
  end

  test "a tool round keeps the same response and echoes the provider's original call id" do
    {session, wire, context} = ready()
    :ok = Session.push_audio(session, @pcm, response_context: context)
    Wire.deliver(wire, %{type: "response.created", response: %{id: "a"}})

    Wire.deliver(wire, %{
      type: "response.function_call_arguments.done",
      response_id: "a",
      name: "lookup",
      arguments: "{}",
      call_id: "x"
    })

    tool = event(session, :tool_call)
    assert tool.arguments == %{}
    :ok = Session.set_input_hold(session, true)

    assert :ok =
             Session.send_tool_result(session, tool.call_ref, %{"ok" => true},
               response_context: context
             )

    _ = :sys.get_state(Session.provider(session))
    refute_received {:hydra_sent, ^wire, %{"type" => "response.create"}}
    :ok = Session.set_input_hold(session, false)

    assert_receive {:hydra_sent, ^wire,
                    %{
                      "type" => "conversation.item.create",
                      "item" => %{
                        "call_id" => "x",
                        "type" => "function_call_output",
                        "output" => json
                      }
                    }}

    assert JSON.decode!(json) == %{"ok" => true}
    assert_receive {:hydra_sent, ^wire, %{"type" => "response.create"}}
    refute_received {:vxpipe_speech, %Event{kind: :response_started}}
    delta(wire, "a")
    turn = event(session, :response_started)
    assert turn.turn_ref == tool.turn_ref
    complete(session, wire, "a", turn)
  end

  test "hold consumes muted microphone frames without disclosing samples and resume accepts a new turn" do
    {session, wire, context} = ready()
    provider = Session.provider(session)
    assert :ok = Session.set_input_hold(session, true)
    assert :ok = HydraSession.submit_input(provider, context, {:audio, @pcm})
    refute_received {:hydra_sent, ^wire, %{"type" => "input_audio_buffer.append"}}
    assert :ok = Session.set_input_hold(session, false)
    assert :ok = Session.push_audio(session, @pcm, response_context: context)
    assert_receive {:hydra_sent, ^wire, %{"type" => "input_audio_buffer.append"}}
  end

  test "loss of the socket ends the allocation without replaying a billable request" do
    {session, wire, _} = ready()
    GenServer.stop(wire)
    assert_receive {:vxpipe_speech_closed, ^session, _}, 1_000
    refute_received {:hydra_wire, _}
  end

  test "wrong negotiated audio closes the session before readiness" do
    {session, wire, request} = start()

    Wire.deliver(wire, %{
      type: "session.configured",
      session: Map.put(request, "output_audio_sample_rate", 24000)
    })

    assert_receive {:vxpipe_speech_closed, ^session, _}, 1_000
    refute_received {:vxpipe_speech, %Event{kind: :ready}}
  end

  for race <- [:before_admission, :outstanding, :after_credit, :rejected] do
    @race race
    test "cut during generation frees the channel for another reply (#{race})" do
      {session, wire, context} = ready()
      first = begin_reply(session, wire, context, "a")

      if @race == :rejected do
        assert :ok = Session.reject_response(session, first.turn_ref)
        assert_receive {:hydra_sent, ^wire, %{"type" => "response.cancel"}}, 1000
      else
        cut(session, wire, first, @race)
      end

      delta(wire, "a")
      next = begin_reply(session, wire, context, "b")
      Wire.deliver(wire, %{type: "response.done", response: %{id: "a", status: "cancelled"}})
      complete(session, wire, "b", next)
    end
  end

  test "a second response waits for local settlement and completed audio cancels locally" do
    {session, wire, context} = ready()
    turn = begin_reply(session, wire, context, "a")
    {:ok, out} = Session.admit_output(session, turn.turn_ref)
    assert_receive {:vxpipe_speech_audio, audio}
    :ok = Session.ack_audio(session, audio)
    done(wire, "a")
    event(session, :output_completed)
    Wire.deliver(wire, %{type: "response.created", response: %{id: "b"}})
    delta(wire, "b")
    :ok = HydraSession.interrupt(Session.provider(session), turn.turn_ref)
    refute_received {:hydra_sent, ^wire, %{"type" => "response.cancel"}}
    :ok = Session.settle_output(session, out, 0)
    complete(session, wire, "b", event(session, :response_started))
  end

  test "45 seconds of generated audio fit a bounded burst and drain on credit" do
    {session, wire, context} = ready()
    turn = begin_reply(session, wire, context, "a")
    encoded = Base.encode64(:binary.copy(@pcm, 150))

    for _ <- 1..15,
        do:
          Wire.deliver(wire, %{
            type: "response.output_audio.delta",
            response_id: "a",
            delta: encoded
          })

    done(wire, "a")
    {:ok, out} = Session.admit_output(session, turn.turn_ref)

    for _ <- 1..16 do
      assert_receive {:vxpipe_speech_audio, audio}, 1000
      :ok = Session.ack_audio(session, audio)
    end

    assert event(session, :output_completed).request_ref == out.ref
    :ok = Session.settle_output(session, out, 45020)
  end

  test "hold drops a raced creation and late tool results do not leak to a successor" do
    {session, wire, context} = ready()
    :ok = Session.push_audio(session, @pcm, response_context: context)
    :ok = Session.set_input_hold(session, true)
    Wire.deliver(wire, %{type: "response.created", response: %{id: "held"}})
    assert_receive {:hydra_sent, ^wire, %{"type" => "response.cancel"}}, 1000
    delta(wire, "held")
    Wire.deliver(wire, %{type: "response.barge_in", reason: "interrupted"})
    :ok = Session.set_input_hold(session, false)
    :ok = Session.push_audio(session, @pcm, response_context: context)
    Wire.deliver(wire, %{type: "response.created", response: %{id: "a"}})

    Wire.deliver(wire, %{
      type: "response.function_call_arguments.done",
      response_id: "a",
      name: "lookup",
      arguments: "{}",
      call_id: "x"
    })

    tool = event(session, :tool_call)
    Wire.deliver(wire, %{type: "response.barge_in", reason: "interrupted"})

    :ok =
      Session.send_tool_result(session, tool.call_ref, %{"ok" => true}, response_context: context)

    turn = begin_reply(session, wire, context, "b")
    complete(session, wire, "b", turn)
    refute_received {:hydra_sent, ^wire, %{"type" => "conversation.item.create"}}
  end

  test "a tool mismatch in the accepted configuration fails before readiness" do
    {session, wire, request} = start()
    Wire.deliver(wire, %{type: "session.configured", session: Map.put(request, "tools", [])})
    assert_receive {:vxpipe_speech_closed, ^session, _}, 1000
  end

  defp cut(session, wire, turn, race) do
    {out, chunk} =
      if race == :before_admission do
        {nil, nil}
      else
        {:ok, out} = Session.admit_output(session, turn.turn_ref)
        assert_receive {:vxpipe_speech_audio, audio}
        if race == :after_credit, do: :ok = Session.ack_audio(session, audio)
        {out, audio}
      end

    if race == :outstanding, do: delta(wire, "a")
    Wire.deliver(wire, %{type: "response.barge_in", reason: "interrupted"})
    assert event(session, :interrupted).turn_ref == turn.turn_ref
    if race == :outstanding, do: :ok = Session.ack_audio(session, chunk)
    output = out || elem(Session.admit_output(session, turn.turn_ref), 1)
    assert event(session, :output_completed).request_ref == output.ref
    assert :ok = Session.settle_output(session, output, 0)
    refute_received {:vxpipe_speech_audio, _}
  end

  defp begin_reply(session, wire, context, id) do
    :ok = Session.push_audio(session, @pcm, response_context: context)
    Wire.deliver(wire, %{type: "response.created", response: %{id: id}})
    delta(wire, id)
    event(session, :response_started)
  end

  defp done(wire, id) do
    Wire.deliver(wire, %{type: "response.output_audio.done", response_id: id})
    Wire.deliver(wire, %{type: "response.done", response: %{id: id, status: "completed"}})
  end

  defp complete(session, wire, id, turn) do
    assert {:ok, out} = Session.admit_output(session, turn.turn_ref)
    assert_receive {:vxpipe_speech_audio, chunk}, 1000
    :ok = Session.ack_audio(session, chunk)
    done(wire, id)
    assert event(session, :output_completed).request_ref == out.ref
    assert :ok = Session.settle_output(session, out, 20)
  end

  defp delta(wire, id),
    do:
      Wire.deliver(wire, %{
        type: "response.output_audio.delta",
        response_id: id,
        delta: Base.encode64(@pcm)
      })

  defp ready do
    {session, wire, request} = start()
    Wire.deliver(wire, %{type: "session.configured", session: request})
    event(session, :ready)
    {session, wire, make_ref()}
  end

  defp start do
    tree = start_supervised!({CapabilityTree, owner: self()})
    {:ok, config} = Hydra.new(api_key: "test-key")

    config =
      Hydra.activate(config, %{system_prompt: "Help."}, [
        %{
          "name" => "lookup",
          "description" => "Find",
          "parametersJsonSchema" => %{"type" => "object"}
        }
      ])

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: HydraSession,
               options: [],
               private: [config: config, wire_module: Wire, wire_options: [observer: self()]],
               owner: self()
             )

    assert_receive {:hydra_wire, wire}, 1000
    Wire.deliver(wire, %{type: "session.created"})

    assert_receive {:hydra_sent, ^wire,
                    %{
                      "type" => "session.configure",
                      "session" =>
                        %{
                          "instructions" => "Help.",
                          "voice" => "zoe",
                          "extra_brain" => false,
                          "generate_initial_response" => false,
                          "tools" => [%{"name" => "lookup"}]
                        } = request
                    }},
                   1000

    refute_received {:vxpipe_speech, %Event{kind: :ready}}
    {session, wire, request}
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 1000
    assert :ok = Session.ack(session, event)
    event
  end
end
