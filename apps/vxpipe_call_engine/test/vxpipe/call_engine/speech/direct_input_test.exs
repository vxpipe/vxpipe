defmodule Vxpipe.CallEngine.Speech.DirectInputTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Media.AudioFrame

  alias Vxpipe.CallEngine.Speech.{
    Allocation,
    CapabilityTree,
    Channel,
    ClipGrant,
    ClipPermit,
    ConversationalSTT,
    Input,
    Session
  }

  alias Vxpipe.CallEngine.{SpeechDeferredSTT, SpeechOnsetProbe, SpeechSessionProbe}

  test "the conversational receiver accepts frames and bytes with its input worker suspended" do
    {session, _, _} = start()
    worker = GenServer.whereis(Input.address(session))
    :ok = :sys.suspend(worker)

    try do
      frame = struct(AudioFrame, payload: <<1, 0>>)
      assert :ok = Session.push_frame(session, frame)
      assert_receive {:recognized_audio, <<1, 0>>}
      assert :ok = Session.push_audio(session, <<2, 0>>)
      assert_receive {:recognized_audio, <<2, 0>>}
    after
      :ok = :sys.resume(worker)
    end
  end

  test "the receiver consumes a busy permit and cannot replay it after space opens" do
    {session, channel, receiver} = start(SpeechDeferredSTT)
    provider = Session.provider(:sys.get_state(receiver).inner)
    :ok = Session.push_audio(session, <<0, 0>>)
    permit = :sys.get_state(channel).direct_permit
    assert {:error, :busy} = Session.push_audio(session, <<1, 0>>)
    assert 2 = GenServer.call(provider, :complete_input)

    replay = {:stt_input, permit, make_ref(), deadline(), {:audio, <<2, 0>>}}
    GenServer.cast(receiver, replay)
    :ok = GenServer.call(receiver, :synchronize)
    assert :ok = Session.push_audio(session, <<3, 0, 4, 0>>)
    assert 4 = GenServer.call(provider, :complete_input)
  end

  test "only the bound receiver and current reference can release a held slot" do
    {session, channel, receiver} = start()
    old = :sys.get_state(channel).direct_permit
    :ok = :sys.suspend(receiver)

    request =
      try do
        request = admit(session, channel)
        current = :sys.get_state(channel).direct_permit
        refute old == current
        worker = GenServer.whereis(Input.address(session))
        GenServer.cast(channel, {:input_result, current, worker, :ok})
        GenServer.cast(channel, {:input_result, old, receiver, :ok})
        assert {:error, :busy} = Session.push_audio(session, <<2, 0>>)
        assert :timeout = :gen_server.wait_response(request, 0)
        request
      after
        :ok = :sys.resume(receiver)
      end

    assert {:reply, :ok} = :gen_server.wait_response(request, 500)
    assert_receive {:recognized_audio, <<1, 0>>}
    refute_received {:recognized_audio, _}
  end

  test "cancelling while queued at the receiver prevents the inner push" do
    {session, channel, receiver} = start()
    :ok = :sys.suspend(receiver)
    request = admit(session, channel)
    Allocation.cancel(session)
    :ok = :sys.resume(receiver)

    assert {:reply, {:error, :session_failed}} = :gen_server.wait_response(request, 500)
    refute_received {:recognized_audio, _}
  end

  test "the receiver rejects expired delivery even if the channel timer has not run" do
    {_, channel, receiver} = start()
    permit = :sys.get_state(channel).direct_permit
    monitor = Process.monitor(receiver)
    expired = System.monotonic_time(:millisecond)
    GenServer.cast(receiver, {:stt_input, permit, make_ref(), expired, {:audio, <<1, 0>>}})
    assert_receive {:DOWN, ^monitor, :process, ^receiver, _}, 500
    refute_received {:recognized_audio, _}
  end

  test "a finite deadline keeps the worker claim even without a clip permit" do
    session = begin_session(SpeechOnsetProbe, [], [], finite_input_deadline: deadline())
    assert_receive {:vxpipe_speech, %{kind: :ready} = ready}, 500
    :ok = Session.ack(session, ready)
    worker = GenServer.whereis(Input.address(session))
    channel = GenServer.whereis(Channel.address(session))
    :ok = :sys.suspend(worker)

    request =
      try do
        request = admit(session, channel)
        assert %{input: %{claimed?: false}, direct_permit: nil} = :sys.get_state(channel)
        request
      after
        :ok = :sys.resume(worker)
      end

    assert {:reply, :ok} = :gen_server.wait_response(request, 500)
    assert_receive {:recognized_audio, <<1, 0>>}
  end

  test "a clip permit alone keeps the authorization check on the worker" do
    permit = ClipPermit.new(ClipGrant.new(%{}, 20), self())
    ClipPermit.revoke(permit)
    session = begin_session(SpeechOnsetProbe, [], [], clip_permit: permit)
    assert_receive {:vxpipe_speech, %{kind: :ready} = ready}, 500
    :ok = Session.ack(session, ready)
    worker = GenServer.whereis(Input.address(session))
    assert_received {:vxpipe_sts_clip_input, _, ^worker}
    assert is_nil(:sys.get_state(Session.provider(session)).direct_input)
    assert {:error, :session_failed} = Session.push_audio(session, <<1, 0>>)
    assert ClipPermit.samples(permit) == 0
    refute_received {:recognized_audio, _}
  end

  test "failure before a local initialization acknowledgement closes immediately" do
    session = begin_session(SpeechSessionProbe, [], input_result: {:error, :session_failed})
    assert_receive {:vxpipe_speech, %{kind: :ready, readiness: :initialized} = ready}, 500
    assert {:error, :session_failed} = Session.push_audio(session, <<0, 0>>)
    assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 500
    assert {:error, :closed} = Session.ack(session, ready)
  end

  test "a conversational failure before exit drains the unacknowledged provider ready" do
    {session, ready} = unacknowledged()
    assert {:error, :closed} = Session.push_audio(session, <<0, 0>>)
    assert :ok = Session.ack(session, ready)
    assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 500
  end

  test "receiver exit before its reply also drains the delivered provider ready" do
    {session, ready} = unacknowledged()
    receiver = Session.provider(session)
    :ok = :sys.suspend(receiver)
    request = admit(session, GenServer.whereis(Channel.address(session)))
    Process.exit(receiver, :kill)
    assert {:reply, {:error, :closed}} = :gen_server.wait_response(request, 500)
    assert :ok = Session.ack(session, ready)
    assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 500
  end

  test "a receiver exit after the input deadline cannot start a readiness drain" do
    {session, ready} = unacknowledged()
    receiver = Session.provider(session)
    channel = GenServer.whereis(Channel.address(session))
    :ok = :sys.suspend(receiver)
    request = admit(session, channel)

    # Advance to the deadline while the watchdog message is still outstanding.
    :sys.replace_state(channel, fn state ->
      put_in(state.input.command.deadline, System.monotonic_time(:millisecond))
    end)

    Process.exit(receiver, :kill)
    assert {:reply, {:error, :session_failed}} = :gen_server.wait_response(request, 500)
    assert {:error, :closed} = Session.ack(session, ready)
  end

  test "a readiness drain ends when the consumer closes the allocation" do
    {session, ready} = unacknowledged()
    assert {:error, :closed} = Session.push_audio(session, <<0, 0>>)
    assert :ok = Session.close(session)
    assert {:error, :closed} = Session.ack(session, ready)
  end

  test "an abandoned readiness drain expires without waiting for another input" do
    {session, ready} = unacknowledged()
    assert {:error, :closed} = Session.push_audio(session, <<0, 0>>)
    assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 2_000
    assert {:error, :closed} = Session.ack(session, ready)
  end

  defp unacknowledged do
    {:ok, descriptor} = SpeechSessionProbe.configure([])
    options = [descriptor: %{descriptor | readiness: :provider_acknowledged}]

    private = [
      ready_fields: [readiness: :provider_acknowledged, provider_request_id: "early"],
      input_result: {:error, :session_failed}
    ]

    session = begin_session(SpeechSessionProbe, options, private)
    assert_receive {:vxpipe_speech, %{kind: :ready, provider_request_id: "early"} = ready}, 500
    {session, ready}
  end

  defp admit(session, channel) do
    command = %{ref: make_ref(), deadline: deadline(), token: :atomics.new(1, [])}
    request = :gen_server.send_request(channel, {:input, session, command, <<1, 0>>})
    assert :sys.get_state(channel).input.command.ref == command.ref
    request
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 2_000

  defp start(provider \\ SpeechOnsetProbe) do
    session = begin_session(provider, [], [])
    assert_receive {:vxpipe_speech, %{kind: :ready} = ready}, 500
    :ok = Session.ack(session, ready)
    {session, GenServer.whereis(Channel.address(session)), Session.provider(session)}
  end

  defp begin_session(provider, options, private, extra \\ []) do
    tree = start_supervised!({CapabilityTree, owner: self()})

    {:ok, session, :starting} =
      Session.start(
        CapabilityTree.scope(tree),
        extra ++
          [
            provider: ConversationalSTT,
            call_timeout: 1_000,
            options: [provider: provider, options: options, vad: false],
            private: [
              recognizer: provider,
              recognizer_options: options,
              recognizer_private: [observer: self()] ++ private
            ]
          ]
      )

    session
  end
end
