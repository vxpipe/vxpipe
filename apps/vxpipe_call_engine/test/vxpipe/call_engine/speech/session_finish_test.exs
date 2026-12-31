defmodule Vxpipe.CallEngine.Speech.SessionFinishTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.ClipTestProvider
  alias Vxpipe.CallEngine.Provider.MorseCode.{Config, Encoder}
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, Channel, Event, Input, Session}
  alias Vxpipe.CallEngine.SpeechSessionProbe
  alias Vxpipe.Providers.MorseCode.STTSession

  test "finish is owner-only, flushes a final unterminated Morse segment once and seals input" do
    session = ready(STTSession, [])
    {:ok, config} = Config.new([])
    {:ok, encoded} = Encoder.encode(config, "T")
    gap = config.end_gap_units * div(config.sample_rate * config.unit_duration_ms, 1_000) * 2
    tail = binary_part(encoded, 0, byte_size(encoded) - gap)
    assert :ok = Session.push_audio(session, tail)
    tasks = start_supervised!({Task.Supervisor, []})
    attempt = Task.Supervisor.async(tasks, fn -> Session.finish_input(session) end)
    assert {:error, :not_owner} = Task.await(attempt)
    assert :ok = Session.finish_input(session)
    assert :ok = Session.finish_input(session)
    assert {:error, :input_finished} = Session.push_audio(session, <<1, 0>>)
    events = through_terminal(session, [])
    assert for(%Event{kind: :turn_ended, text: text} <- events, do: text) == ["T"]
    refute_received {:vxpipe_speech, %Event{session: ^session}}
    assert :ok = Session.close(session)
  end

  test "expired finish cannot enter the provider or prevent the owner's next audio" do
    session = ready(STTSession, [])

    assert {:error, :command_timeout} =
             Session.finish_input(session, System.monotonic_time(:millisecond))

    refute_received {:vxpipe_speech, %Event{session: ^session, kind: :input_finished}}
    {:ok, config} = Config.new([])
    samples = div(config.window_duration_ms * config.sample_rate, 1000)
    assert :ok = Session.push_audio(session, :binary.copy(<<0, 0>>, samples))
    assert :ok = Session.finish_input(session)
    assert [%Event{kind: :input_finished}] = through_terminal(session, [])
    assert :ok = Session.close(session)
  end

  test "an incomplete Morse window cannot produce a successful terminal" do
    session = ready(STTSession, [])
    assert :ok = Session.push_audio(session, <<1, 0>>)
    assert {:error, :session_failed} = Session.finish_input(session)
    refute_received {:vxpipe_speech, %Event{session: ^session, kind: :input_finished}}
  end

  test "finite bit alone or a conversational turn boundary cannot authorize a finish" do
    {:ok, desc} = STTSession.configure([])

    for descriptor <- [desc, %{desc | finite_input?: false, turn_finalize?: true}] do
      session = ready(SpeechSessionProbe, descriptor: descriptor)
      assert {:error, :unsupported_operation} = Session.finish_input(session)
      assert :ok = Session.push_audio(session, <<0, 0>>)
      assert :ok = Session.close(session)
    end
  end

  test "a provider callback cannot override a model without finite input" do
    {session, provider} = controlled_clip("conversational")
    assert {:error, :unsupported_operation} = Session.finish_input(session)
    refute_received {:clip_command, ^provider, :finish, _}
  end

  test "an activity boundary cannot stand in for accepted clip audio" do
    {session, _} = controlled_clip("hybrid")
    assert {:error, :unsupported_operation} = Session.input_activity(session, :ended)
    assert {:error, :no_audio} = Session.finish_input(session)
  end

  test "a queued push or finish cannot authorize provider events before the worker takes it" do
    {session, provider} = controlled_clip("clip")
    channel = GenServer.whereis(Channel.address(session))
    worker = GenServer.whereis(Input.address(session))
    fields = [turn_ref: make_ref(), text: "early", endpointing: :provider_gap]

    for {operation, event, good} <- [
          {:audio, {:emit, :turn_ended, fields}, {:audio, <<1, 0>>}},
          {:finish_input, {:emit, :input_finished, []}, :finish}
        ] do
      command = %{
        ref: make_ref(),
        token: :atomics.new(1, []),
        deadline: session.finite_input_deadline
      }

      {command, payload} =
        if operation == :audio,
          do: {command, <<1, 0>>},
          else: {Map.put(command, :operation, :finish_input), <<>>}

      :ok = :sys.suspend(worker)

      request =
        try do
          ticket = :gen_server.send_request(channel, {:input, session, command, payload})
          assert :sys.get_state(channel).input.command.ref == command.ref
          assert {:error, _} = GenServer.call(provider, event)
          ticket
        after
          :ok = :sys.resume(worker)
        end

      assert_receive {:clip_command, ^provider, ^good, reply}, 1_000
      GenServer.reply(reply, :ok)
      assert {:reply, :ok} = :gen_server.wait_response(request, 1_000)
      refute_received {:vxpipe_speech, %Event{session: ^session}}
    end

    assert :ok = GenServer.call(provider, {:emit, :input_finished, []})
    assert [%Event{kind: :input_finished}] = through_terminal(session, [])
  end

  defp controlled_clip(model) do
    tree = start_supervised!({CapabilityTree, owner: self()})

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: ClipTestProvider,
               options: [model: model, encoding: :linear16, sample_rate: 16_000],
               private: [observer: self()],
               finite_input_deadline: System.monotonic_time(:millisecond) + 4_000
             )

    assert_receive {:allocated, provider, ^session}, 1_000
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}, 1_000
    assert :ok = Session.ack(session, ready)
    {session, provider}
  end

  test "an ordered clip cannot finish or accept a final before audio" do
    tree = start_supervised!({CapabilityTree, owner: self()})

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: STTSession,
               options: [],
               finite_input_deadline: System.monotonic_time(:millisecond) + 2_000
             )

    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}, 1_000
    assert :ok = Session.ack(session, ready)
    assert {:error, :no_audio} = Session.finish_input(session)
    refute_received {:vxpipe_speech, %Event{session: ^session, kind: :input_finished}}
    assert :ok = Session.push_audio(session, :binary.copy(<<0, 0>>, 160))
    assert :ok = Session.finish_input(session)
    assert [%Event{kind: :input_finished}] = through_terminal(session, [])
  end

  test "an ordered clip drains prior events before another push or finish" do
    tree = start_supervised!({CapabilityTree, owner: self()})

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: STTSession,
               options: [],
               finite_input_deadline: System.monotonic_time(:millisecond) + 2_000
             )

    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}, 1_000
    assert :ok = Session.ack(session, ready)
    {:ok, config} = Config.new([])
    {:ok, pcm} = Encoder.encode(config, "E")
    assert :ok = Session.push_audio(session, pcm)
    assert_receive {:vxpipe_speech, %Event{session: ^session} = first}, 1_000
    assert {:error, :busy} = Session.push_audio(session, pcm)
    assert {:error, :busy} = Session.finish_input(session)
    assert "E" = through_final(session, first)
    assert :ok = Session.finish_input(session)
    assert [%Event{kind: :input_finished}] = through_terminal(session, [])
  end

  test "a final queued behind a partial before the first push has no accepted audio" do
    tree = start_supervised!({CapabilityTree, owner: self()})

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: ClipTestProvider,
               options: [encoding: :linear16, sample_rate: 16_000],
               private: [observer: self()],
               finite_input_deadline: System.monotonic_time(:millisecond) + 2_000
             )

    assert_receive {:allocated, provider, ^session}, 1_000
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}, 1_000
    ref = make_ref()
    :ok = GenServer.call(provider, {:emit, :transcript, [turn_ref: ref, text: "partial"]})
    fields = [turn_ref: ref, text: "no audio", endpointing: :provider_gap]
    assert {:error, _} = GenServer.call(provider, {:emit, :turn_ended, fields})
    assert :ok = Session.ack(session, ready)
    assert_receive {:vxpipe_speech, %Event{kind: :transcript} = partial}
    assert {:error, :busy} = Session.push_audio(session, <<0, 0>>)
    refute_received {:clip_command, ^provider, _, _}
    assert :ok = Session.ack(session, partial)
    refute_received {:vxpipe_speech, %Event{kind: :turn_ended}}
    assert :ok = Session.close(session)
  end

  for failure <- [:busy, :session_failed, :provider_down] do
    test "a first push ending with #{failure} cannot leak a final or hold the channel open" do
      tree = start_supervised!({CapabilityTree, owner: self()})
      observer = self()

      consumer =
        Task.Supervisor.async(start_supervised!({Task.Supervisor, []}), fn ->
          assert {:ok, session, :starting} =
                   Session.start(CapabilityTree.scope(tree),
                     provider: ClipTestProvider,
                     options: [encoding: :linear16, sample_rate: 16_000],
                     private: [observer: observer],
                     finite_input_deadline: System.monotonic_time(:millisecond) + 4_000
                   )

          assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}, 1_000
          assert :ok = Session.ack(session, ready)
          result = Session.push_audio(session, <<0, 0>>)
          assert_receive :check, 2_000
          refute_received {:vxpipe_speech, %Event{session: ^session, kind: :turn_ended}}
          result
        end)

      assert_receive {:allocated, provider, session}, 1_000
      assert_receive {:clip_command, ^provider, {:audio, _}, reply}, 1_000
      channel = GenServer.whereis(Channel.address(session))
      monitor = Process.monitor(channel)
      fields = [turn_ref: make_ref(), text: "not accepted", endpointing: :provider_gap]
      :ok = GenServer.call(provider, {:emit, :turn_ended, fields})

      case unquote(failure) do
        :provider_down -> Process.exit(provider, :kill)
        reason -> GenServer.reply(reply, {:error, reason})
      end

      assert_receive {:DOWN, ^monitor, :process, ^channel, _reason}, 1_000
      send(consumer.pid, :check)
      assert {:error, reason} = Task.await(consumer)
      assert reason in [:session_failed, :closed]
    end
  end

  test "an ordered clip rejects an unsolicited terminal and respects the allocation deadline" do
    tree = start_supervised!({CapabilityTree, owner: self()})
    deadline = System.monotonic_time(:millisecond) + 600

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: ClipTestProvider,
               options: [encoding: :linear16, sample_rate: 16_000],
               private: [observer: self()],
               finite_input_deadline: deadline
             )

    assert_receive {:allocated, provider, ^session}, 500
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}, 500
    :ok = Session.ack(session, ready)
    assert {:error, _} = GenServer.call(provider, {:emit, :input_finished, []})
    :ok = GenServer.call(provider, {:emit, :transcript, [turn_ref: make_ref(), text: "partial"]})
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :transcript} = partial}
    Process.send_after(self(), :past_deadline, deadline + 1, abs: true)
    assert_receive :past_deadline, 1_000
    assert {:error, :command_timeout} = Session.push_audio(session, <<0, 0>>)
    assert {:error, :command_timeout} = Session.finish_input(session)
    assert {:error, :command_timeout} = Session.ack(session, partial)
    assert {:error, :command_timeout} = Session.describe(session)
    refute_received {:clip_command, ^provider, _, _}
    assert :ok = Session.close(session)
  end

  defp ready(provider, options) do
    tree =
      start_supervised!(Supervisor.child_spec({CapabilityTree, owner: self()}, id: make_ref()))

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: provider,
               options: options,
               private: [observer: self(), input_result: :ok]
             )

    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}, 1_000
    assert :ok = Session.ack(session, ready)
    session
  end

  defp through_final(session, event) do
    assert :ok = Session.ack(session, event)

    if event.kind == :turn_ended do
      event.text
    else
      assert_receive {:vxpipe_speech, %Event{session: ^session} = next}, 1_000
      through_final(session, next)
    end
  end

  defp through_terminal(session, events) do
    assert_receive {:vxpipe_speech, %Event{session: ^session} = event}, 1_000
    assert :ok = Session.ack(session, event)

    if event.kind == :input_finished,
      do: Enum.reverse([event | events]),
      else: through_terminal(session, [event | events])
  end
end
