defmodule Vxpipe.Gateway.Media.OutputInterruptTest do
  use ExUnit.Case, async: true

  import Vxpipe.Gateway.TestArbiterOutput

  alias Vxpipe.CallEngine.Media.OutputSink

  test "an interruption queued before a matching completion cannot turn that receipt into zero" do
    {output, native} = start_output()
    assert :ok = OutputSink.push(output, %{direct("agent") | audio_scope: :conversation})
    assert_receive {:pace, ^native, tick}
    assert :ok = OutputSink.finish(output, "agent", self())

    :ok = :sys.suspend(output)

    request =
      try do
        request =
          :gen_server.send_request(output, {:vxpipe_audio_output_interrupt, "agent", self()})

        send(native, tick)
        assert :sys.get_state(native).current == nil
        request
      after
        :ok = :sys.resume(output)
      end

    assert {:reply, {:ok, 20}} = :gen_server.wait_response(request, 1_000)
    refute_received {:vxpipe_audio_playback, ^output, "agent", {:completed, _}}
    assert :ok = OutputSink.push(output, direct("next"))
    assert_receive {:pace, ^native, _}
  end

  test "an unrelated completion or a native clear cannot acknowledge a direct interrupt" do
    {output, native} = start_output()
    assert :ok = OutputSink.push(output, direct("agent"))
    assert_receive {:pace, ^native, tick}
    token = :sys.get_state(output).current.token

    clear = :gen_server.send_request(native, :vxpipe_audio_output_clear)
    send(native, tick)
    assert {:reply, {:ok, 20}} = :gen_server.wait_response(clear, 1_000)
    assert is_nil(:sys.get_state(native).current)

    :ok = :sys.suspend(output)

    request =
      try do
        request =
          :gen_server.send_request(output, {:vxpipe_audio_output_interrupt, "agent", self()})

        send(output, {:vxpipe_audio_playback, native, "stale", {:completed, 100}})
        send(output, {:vxpipe_audio_playback, self(), token, {:completed, 200}})
        request
      after
        :ok = :sys.resume(output)
      end

    assert {:reply, {:error, :wrong_turn}} = :gen_server.wait_response(request, 1_000)
    refute_received {:vxpipe_audio_playback, ^output, "agent", {:completed, _}}
    assert :ok = OutputSink.push(output, direct("next"))
    assert_receive {:pace, ^native, _}
  end

  test "a playback callback can interrupt a turn pushed by a separate worker" do
    {output, native} = start_output()
    tasks = start_supervised!({Task.Supervisor, []})
    frame = direct("agent")

    producer = Task.Supervisor.async(tasks, fn -> OutputSink.push(output, frame) end)
    assert :ok = Task.await(producer)
    assert_receive {:pace, ^native, tick}

    request = :gen_server.send_request(output, {:vxpipe_audio_output_interrupt, "agent", self()})
    assert :sys.get_state(output).clearing?
    send(native, tick)
    assert {:reply, {:ok, 20}} = :gen_server.wait_response(request, 1_000)
  end

  test "only the direct producer or its callback can interrupt the turn" do
    {output, native} = start_output()
    callback = self()
    tasks = start_supervised!({Task.Supervisor, []})
    frame = direct("agent")

    producer =
      Task.Supervisor.async(tasks, fn ->
        assert :ok = OutputSink.push(output, frame)
        send(callback, :pushed)
        assert_receive :interrupt, 1_000
        OutputSink.interrupt(output, "agent", callback)
      end)

    assert_receive :pushed
    assert_receive {:pace, ^native, tick}

    other =
      Task.Supervisor.async(tasks, fn ->
        GenServer.call(output, {:vxpipe_audio_output_interrupt, "agent", callback}, 500)
      end)

    assert {:error, :wrong_turn} = Task.await(other)
    send(producer.pid, :interrupt)
    send(native, tick)
    assert {:ok, 20} = Task.await(producer)
  end

  for completed? <- [true, false], failure <- [:timeout, :down] do
    @completed completed?
    @failure failure
    test "an interrupt with matching completion #{completed?} on native #{failure}" do
      {output, native} = start_output()
      monitor = Process.monitor(output)
      assert :ok = OutputSink.push(output, direct("agent"))
      assert_receive {:pace, ^native, tick}
      assert :ok = OutputSink.finish(output, "agent", self())
      :ok = :sys.suspend(native)
      :ok = :sys.suspend(output)

      request =
        :gen_server.send_request(output, {:vxpipe_audio_output_interrupt, "agent", self()})

      try do
        if @completed do
          send(native, tick)
          :ok = :sys.resume(native)
          assert :sys.get_state(native).current == nil
          :ok = :sys.suspend(native)
        end

        :ok = :sys.resume(output)
        state = :sys.get_state(output)
        assert state.clearing?

        if @failure == :timeout do
          [{_, {_, _, ref}}] = :gen_server.reqids_to_list(state.requests)
          send(output, {:request_timeout, ref})
        else
          Process.exit(native, :kill)
        end

        response = :gen_server.wait_response(request, 1_000)

        if @completed do
          assert {:reply, {:ok, 20}} = response
        else
          assert {:error, _} = response
        end

        assert_receive {:vxpipe_connection_unavailable, :audio_output}

        assert_receive {:DOWN, ^monitor, :process, ^output,
                        {:shutdown, :audio_output_unavailable}}
      after
        if @failure == :timeout, do: :sys.resume(native)
      end
    end
  end

  test "a shared interrupt waits for the current packet and discards queued audio" do
    {output, native} = start_output()
    frame = direct("agent")
    assert :ok = OutputSink.push(output, %{frame | payload: frame.payload <> frame.payload})
    assert_receive {:pace, ^native, tick}
    token = :sys.get_state(output).current.token

    assert {:error, :wrong_turn} =
             GenServer.call(native, {:vxpipe_audio_output_interrupt, token, output, :shared}, 500)

    assert {:error, :wrong_turn} =
             GenServer.call(native, {:vxpipe_audio_output_interrupt, token, self(), :shared}, 500)

    assert is_nil(:sys.get_state(native).pending_clear)
    assert {:error, :wrong_turn} = OutputSink.interrupt(output, "other", self())

    interrupt =
      :gen_server.send_request(output, {:vxpipe_audio_output_interrupt, "agent", self()})

    assert :sys.get_state(output).clearing?
    assert :timeout = :gen_server.wait_response(interrupt, 0)
    send(native, tick)
    assert {:reply, {:ok, 20}} = :gen_server.wait_response(interrupt, 1_000)
    refute_received {:pace, ^native, _}
    assert :ok = OutputSink.push(output, direct("next"))
    assert_receive {:pace, ^native, _}
  end
end
