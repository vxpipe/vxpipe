defmodule Vxpipe.Gateway.WebRTC.OpusDecoderTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Gateway.WebRTC.OpusDecoder

  test "equal positions cannot resume sharing once the room has decoded independently" do
    {:ok, speech} = OpusDecoder.new(16_000)
    {:ok, room} = OpusDecoder.new(16_000)
    [a, b, c] = Vxpipe.Gateway.TestOpusPackets.encode(3)
    {:ok, _} = OpusDecoder.decode(speech, a)
    {:ok, 1, first} = OpusDecoder.snapshot(speech)
    assert :ok = OpusDecoder.restore(room, first)
    {:ok, _} = OpusDecoder.decode(speech, b)
    {:ok, _} = OpusDecoder.decode(room, c)
    {:ok, _} = OpusDecoder.decode(speech, c)
    {:ok, 3, third} = OpusDecoder.snapshot(speech)
    assert :miss = OpusDecoder.restore(room, third)
  end

  test "only an immutable post-state can advance the next matching private decoder" do
    {:ok, speech} = OpusDecoder.new(16_000)
    {:ok, room} = OpusDecoder.new(16_000)
    {:ok, other_rate} = OpusDecoder.new(48_000)
    {:ok, reference} = OpusDecoder.new(16_000)
    [a, b, c] = Vxpipe.Gateway.TestOpusPackets.encode(3)
    assert :miss = OpusDecoder.snapshot(speech)
    assert {:ok, _} = OpusDecoder.decode(speech, a)
    assert {:ok, 1, first} = OpusDecoder.snapshot(speech)
    assert {:ok, _} = OpusDecoder.decode(speech, b)
    assert {:ok, 2, second} = OpusDecoder.snapshot(speech)
    assert {:error, :invalid_packet} = OpusDecoder.decode(first, b)
    assert :miss = OpusDecoder.snapshot(first)
    assert :miss = OpusDecoder.restore(room, speech)
    assert :miss = OpusDecoder.restore(room, second)
    assert :miss = OpusDecoder.restore(other_rate, first)
    assert :ok = OpusDecoder.restore(room, first)
    assert :miss = OpusDecoder.restore(room, first)
    assert :miss = OpusDecoder.restore(first, second)
    {:ok, _} = OpusDecoder.decode(reference, a)
    {:ok, expected} = OpusDecoder.decode(reference, c)
    assert {:ok, ^expected} = OpusDecoder.decode(room, c)
  end

  test "a failed or omitted decode cannot pass as a fresh decoder" do
    {:ok, speech} = OpusDecoder.new(16_000)
    {:ok, room} = OpusDecoder.new(16_000)
    assert {:error, :invalid_packet} = OpusDecoder.decode(speech, <<255>>)
    assert :miss = OpusDecoder.snapshot(speech)
    assert {:ok, _} = OpusDecoder.decode(speech, hd(Vxpipe.Gateway.TestOpusPackets.encode(1)))
    assert {:ok, 2, snapshot} = OpusDecoder.snapshot(speech)
    assert :miss = OpusDecoder.restore(room, snapshot)
  end

  test "a snapshot outlives its producer and only one consumer can take it" do
    tasks = start_supervised!(Task.Supervisor)

    producer =
      Task.Supervisor.async_nolink(tasks, fn ->
        {:ok, speech} = OpusDecoder.new(16_000)
        [packet] = Vxpipe.Gateway.TestOpusPackets.encode(1)
        {:ok, _} = OpusDecoder.decode(speech, packet)
        OpusDecoder.snapshot(speech)
      end)

    {:ok, 1, snapshot} = Task.await(producer)

    results =
      1..8
      |> Task.async_stream(
        fn _ ->
          {:ok, room} = OpusDecoder.new(16_000)
          OpusDecoder.restore(room, snapshot)
        end,
        timeout: 1_000
      )
      |> Enum.frequencies()

    assert results == %{{:ok, :ok} => 1, {:ok, :miss} => 7}
  end
end
