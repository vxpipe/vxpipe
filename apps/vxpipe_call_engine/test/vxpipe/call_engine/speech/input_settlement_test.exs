defmodule Vxpipe.CallEngine.Speech.InputSettlementTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Speech.{
    Allocation,
    CapabilityTree,
    Channel,
    ConversationalSTT,
    Input,
    ScopeControl,
    Session
  }

  alias Vxpipe.CallEngine.{SpeechSessionOwner, SpeechSessionProbe}

  test "an authorized close survives the public timeout fallback when the channel is held" do
    {session, channel, job} = public_push()
    monitor = Process.monitor(channel)
    :ok = :sys.suspend(channel)
    assert {:ok, _} = ScopeControl.close(session, :closed, deadline())
    assert {:error, :closed} = Task.await(job, 2_000)
    assert_receive {:DOWN, ^monitor, :process, ^channel, _}, 500
  end

  test "an admitted public request still reports failure if the revoked channel dies" do
    {session, channel, job} = public_push()
    Allocation.cancel(session)
    Process.exit(channel, :kill)
    assert {:error, :session_failed} = Task.await(job, 2_000)
  end

  defp public_push do
    tree = start_supervised!({CapabilityTree, owner: self()})
    consumer = start_supervised!({SpeechSessionOwner, self()})
    tasks = start_supervised!({Task.Supervisor, name: __MODULE__.Tasks})

    {:ok, session, :starting} =
      Session.start(CapabilityTree.scope(tree),
        provider: SpeechSessionProbe,
        consumer: consumer,
        call_timeout: 600,
        private: [observer: self(), hold_input?: true]
      )

    assert_receive {:speech_owner, ^consumer, {:vxpipe_speech, ready}}, 500
    :ok = SpeechSessionOwner.run(consumer, fn _ -> Session.ack(session, ready) end)

    job =
      Task.Supervisor.async_nolink(tasks, fn ->
        SpeechSessionOwner.run(consumer, fn _ -> Session.push_audio(session, <<1, 0>>) end)
      end)

    assert_receive {:probe_input, _}, 500
    channel = GenServer.whereis(Channel.address(session))
    {session, channel, job}
  end

  # Hold the selected receiver so the channel has an admitted, unsettled
  # command. The real producer monitor and owner can now race the result.
  for route <- [:worker, :direct] do
    @route route

    test "#{route} reports a provider failure when DOWN wins without evidence" do
      {session, _, _, request} = pending(@route)
      Process.exit(Session.provider(session), :kill)
      assert {:reply, {:error, :session_failed}} = :gen_server.wait_response(request, 500)
      assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 500
      refute_received {:probe_input, _}
    end

    test "#{route} reports a failed admission after revocation even when DOWN wins" do
      {session, _, _, request} = pending(@route)
      Allocation.cancel(session)
      Process.exit(Session.provider(session), :kill)
      assert {:reply, {:error, :session_failed}} = :gen_server.wait_response(request, 500)
      refute_received {:probe_input, _}
    end

    for first <- [:result, :shutdown, :expiry] do
      @first first
      test "#{route} preserves an authorized close with #{first} first in the channel mailbox" do
        {session, channel, receiver, request} = pending(@route)
        :ok = :sys.suspend(channel)

        try do
          queue_first(@first, channel, receiver)
          assert {:ok, _} = ScopeControl.close(session, :closed, deadline())
        after
          :ok = :sys.resume(channel)
        end

        assert {:reply, {:error, :closed}} = :gen_server.wait_response(request, 500)
        refute_received {:vxpipe_speech_closed, ^session, _}
      end
    end
  end

  defp queue_first(:result, _channel, receiver) do
    :ok = :sys.resume(receiver)
    _ = :sys.get_state(receiver)
    assert_received {:probe_input, _}
  end

  defp queue_first(:expiry, channel, _receiver) do
    send(channel, {:input_expired, :sys.get_state(channel).input.command.ref})
  end

  defp queue_first(:shutdown, _channel, _receiver), do: :ok

  defp pending(route) do
    tree = start_supervised!({CapabilityTree, owner: self()})
    private = [observer: self(), input_result: :ok]

    options =
      case route do
        :worker ->
          [provider: SpeechSessionProbe, private: private]

        :direct ->
          [
            provider: ConversationalSTT,
            options: [provider: SpeechSessionProbe, options: [], vad: false],
            private: [
              recognizer: SpeechSessionProbe,
              recognizer_options: [],
              recognizer_private: private
            ]
          ]
      end

    {:ok, session, :starting} = Session.start(CapabilityTree.scope(tree), options)
    assert_receive {:vxpipe_speech, %{kind: :ready} = ready}, 500
    :ok = Session.ack(session, ready)
    channel = GenServer.whereis(Channel.address(session))

    receiver =
      if route == :direct,
        do: Session.provider(session),
        else: GenServer.whereis(Input.address(session))

    :ok = :sys.suspend(receiver)
    command = %{ref: make_ref(), deadline: deadline(), token: :atomics.new(1, [])}
    request = :gen_server.send_request(channel, {:input, session, command, <<1, 0>>})
    assert :sys.get_state(channel).input.command.ref == command.ref
    {session, channel, receiver, request}
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 2_000
end
