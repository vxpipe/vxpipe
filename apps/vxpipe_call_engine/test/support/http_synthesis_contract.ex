defmodule Vxpipe.CallEngine.HTTPSynthesisContract do
  @moduledoc "Loopback HTTP/1.1 streaming and connection checks for complete-phrase synthesis."

  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias Vxpipe.CallEngine.Speech.{Audio, Event, Session}

  @first :binary.copy(<<1, 0>>, 480)
  @tail :binary.copy(<<2, 0>>, 480)
  @cancelled_tail :binary.copy(<<3, 0>>, 480)

  def check(session, server, model) do
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    observe_pool(port)
    scope = %{session: session, server: server, model: model}
    first = begin_reply(scope, "One.", :connect)
    finish_reply(scope, first)

    # Leave the connection idle after settlement, with no pending speech.
    refute_receive {:tts_http_request, _, _, _, _}, 100
    second = begin_reply(scope, "Two.", :reuse)
    assert second.peer == first.peer
    finish_reply(scope, second)

    interrupted = begin_reply(scope, "Three.", :reuse)
    assert interrupted.peer == first.peer
    stop_reply(scope, interrupted)

    # A caller should get a fresh reply even while the old server has more to send.
    replacement = begin_reply(scope, "Four.", :connect, [interrupted.peer])
    refute replacement.peer == first.peer
    release_cancelled(interrupted)
    finish_reply(scope, replacement)
    assert :ok = Session.close(session)
    refute_received {:tts_http_request, _, _, _, _}
    refute_received {:http_pool, _, _}
    refute_received {:vxpipe_speech_audio, _}
    refute_received {:vxpipe_speech, _}
  end

  defp begin_reply(%{session: session} = scope, text, connection, held \\ []) do
    assert {:ok, %{ref: ref} = handle} = Session.speak(session, text)
    assert %Event{request_ref: ^ref} = event(session, :input_submitted)
    assert_receive {:http_pool, :queue, wait}, 2_000
    assert System.convert_time_unit(wait, :native, :millisecond) < 2_000
    assert_receive {:http_pool, ^connection, _}, 2_000
    assert_receive {:tts_http_request, peer, _, :matched, body}, 2_000
    assert body["model"] == scope.model
    assert body["input"] == text
    assert body["stream"] == true
    assert_receive {:held, ^peer, ticket}, 2_000
    assert {:ok, peers} = ThousandIsland.connection_pids(scope.server)
    assert Enum.sort(peers) == Enum.sort([peer | held])

    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^ref, payload: @first} = audio},
                   2_000

    assert :ok = Session.validate_audio(session, audio)
    refute_received {:vxpipe_speech, %Event{request_ref: ^ref, kind: :completed}}
    %{handle: handle, peer: peer, ticket: ticket, audio: audio}
  end

  defp finish_reply(%{session: session}, reply) do
    ref = reply.handle.ref
    assert :ok = Session.ack_audio(session, reply.audio)
    send(reply.peer, {:release, reply.ticket, @tail})
    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^ref, payload: @tail} = last}, 2_000
    assert :ok = Session.validate_audio(session, last)
    assert :ok = Session.ack_audio(session, last)
    assert %Event{request_ref: ^ref, usage: usage} = event(session, :completed)
    assert usage.generated_bytes == byte_size(@first) + byte_size(@tail)
    assert :ok = Session.settle_output(session, reply.handle, 40)
  end

  defp stop_reply(%{session: session}, reply) do
    ref = reply.handle.ref
    assert {:ok, ticket} = Session.fence_output(session, reply.handle)
    assert {:ok, _} = Session.cancel(session, ticket, 0)
    assert %Event{request_ref: ^ref} = event(session, :cancelled)
    assert {:error, :stale_audio} = Session.ack_audio(session, reply.audio)
  end

  defp release_cancelled(%{peer: peer} = reply) do
    monitor = Process.monitor(peer)
    send(peer, {:release, reply.ticket, @cancelled_tail})
    assert_receive {:DOWN, ^monitor, :process, ^peer, _}, 2_000
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 2_000
    assert :ok = Session.ack(session, event)
    event
  end

  # Bandit writes the first chunk before enumerating the response tail.
  def chunks(delta, done) do
    owner = self()

    Stream.map([:first, :tail], fn
      :first ->
        delta.(@first)

      :tail ->
        ticket = make_ref()
        send(owner, {:held, self(), ticket})

        receive do
          {:release, ^ticket, payload} -> delta.(payload) <> done
        after
          10_000 -> raise "streaming response was never released"
        end
    end)
  end

  defp observe_pool(port) do
    id = make_ref()
    events = [[:finch, :queue, :stop], [:finch, :connect, :stop], [:finch, :reused_connection]]
    :ok = :telemetry.attach_many(id, events, &__MODULE__.pool_event/4, {port, self()})
    on_exit(fn -> :telemetry.detach(id) end)
  end

  def pool_event([:finch, :queue, :stop], time, %{request: %{port: port}}, {port, owner}),
    do: send(owner, {:http_pool, :queue, time.duration})

  def pool_event([:finch, :connect, :stop], time, %{port: port}, {port, owner}),
    do: send(owner, {:http_pool, :connect, time.duration})

  def pool_event([:finch, :reused_connection], _, %{port: port}, {port, owner}),
    do: send(owner, {:http_pool, :reuse, nil})

  def pool_event(_, _, _, _), do: :ok
end
