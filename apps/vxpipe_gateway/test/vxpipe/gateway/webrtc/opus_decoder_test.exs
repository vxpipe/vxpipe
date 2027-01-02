defmodule Vxpipe.Gateway.WebRTC.OpusDecoderTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Gateway.TestOpusPackets
  alias Vxpipe.Gateway.WebRTC.OpusDecoder

  for rate <- [16_000, 48_000] do
    test "a shared frame leaves the #{rate} Hz room decoder ready for independent decoding" do
      rate = unquote(rate)
      {:ok, speech} = OpusDecoder.new(rate)
      {:ok, room} = OpusDecoder.new(rate)
      {:ok, reference} = OpusDecoder.new(rate)
      [a, b, c] = TestOpusPackets.encode(3)
      assert {:ok, pcm} = OpusDecoder.decode({:candidate, speech}, a)
      assert {:ok, ^pcm} = OpusDecoder.decode(reference, a)
      assert {window, 1} = OpusDecoder.offer(speech)
      assert {:ok, _} = OpusDecoder.decode({:candidate, speech}, b)

      assert {:ok, ^pcm} = OpusDecoder.reuse(room, window, 1, a)
      assert {:ok, expected} = OpusDecoder.decode(reference, c)
      assert {:ok, ^expected} = OpusDecoder.decode(room, c)
    end
  end

  test "a missed or malformed decode cannot be published, replayed or skipped" do
    {:ok, speech} = OpusDecoder.new(16_000)
    [packet] = TestOpusPackets.encode(1)
    assert nil == OpusDecoder.offer(speech)
    assert {:error, :invalid_packet} = OpusDecoder.decode({:candidate, speech}, <<255>>)
    assert nil == OpusDecoder.offer(speech)
    assert {:ok, _} = OpusDecoder.decode({:candidate, speech}, packet)
    assert nil == OpusDecoder.offer(speech)
  end

  test "a consumer cannot splice a different decoder history, packet or rate" do
    [a, b] = TestOpusPackets.encode(2)
    {:ok, first} = OpusDecoder.new(16_000)
    {:ok, second} = OpusDecoder.new(16_000)
    {:ok, room} = OpusDecoder.new(16_000)
    {:ok, other_rate} = OpusDecoder.new(48_000)
    {left, 1, _} = publish(first, a)
    {right, 1, _} = publish(second, b)
    {^right, 2, _} = publish(second, a)
    assert :miss = OpusDecoder.reuse(other_rate, left, 1, a)
    assert :miss = OpusDecoder.reuse(room, left, 1, b)
    assert :miss = OpusDecoder.reuse(room, right, 2, a)
    assert {:ok, _} = OpusDecoder.reuse(room, left, 1, a)
    assert :miss = OpusDecoder.reuse(room, left, 1, a)
    assert :miss = OpusDecoder.reuse(room, right, 2, a)
  end

  test "a stalled consumer retires the bounded window on the 25th offer" do
    {:ok, speech} = OpusDecoder.new(48_000)
    {:ok, room} = OpusDecoder.new(48_000)
    [packet] = TestOpusPackets.encode(1)
    {window, 1, _} = publish(speech, packet)
    for position <- 2..24, do: assert({^window, ^position, _} = publish(speech, packet))

    for _ <- 1..3 do
      assert {:ok, _} = OpusDecoder.decode({:candidate, speech}, packet)
      assert nil == OpusDecoder.offer(speech)
    end

    assert :miss = OpusDecoder.reuse(room, window, 1, packet)
  end

  test "slots rotate on consumption and never serve the same occurrence twice" do
    {:ok, speech} = OpusDecoder.new(48_000)
    {:ok, room} = OpusDecoder.new(48_000)
    [packet] = TestOpusPackets.encode(1)

    for position <- 1..51 do
      {window, ^position, pcm} = publish(speech, packet)
      assert {:ok, ^pcm} = OpusDecoder.reuse(room, window, position, packet)
      assert :miss = OpusDecoder.reuse(room, window, position, packet)
    end
  end

  test "a window survives producer termination and transfers PCM only once" do
    [packet] = TestOpusPackets.encode(1)
    tasks = start_supervised!({Task.Supervisor, name: {:global, {__MODULE__, make_ref()}}})

    producer =
      Task.Supervisor.async_nolink(tasks, fn ->
        {:ok, speech} = OpusDecoder.new(16_000)
        publish(speech, packet)
      end)

    {window, 1, pcm} = Task.await(producer)

    results =
      1..8
      |> Task.async_stream(
        fn _ ->
          {:ok, room} = OpusDecoder.new(16_000)
          OpusDecoder.reuse(room, window, 1, packet)
        end,
        timeout: 1_000
      )
      |> Enum.frequencies()

    assert results == %{{:ok, {:ok, pcm}} => 1, {:ok, :miss} => 7}
  end

  test "a malformed packet stops further copies without invalidating the room's decoder" do
    {:ok, speech} = OpusDecoder.new(16_000)
    {:ok, room} = OpusDecoder.new(16_000)
    {:ok, reference} = OpusDecoder.new(16_000)
    [first, last] = TestOpusPackets.encode(2)
    {window, 1, pcm} = publish(speech, first)
    assert {:ok, ^pcm} = OpusDecoder.decode(reference, first)
    assert {:ok, ^pcm} = OpusDecoder.reuse(room, window, 1, first)
    assert {:error, :invalid_packet} = OpusDecoder.decode({:candidate, speech}, <<255>>)
    assert nil == OpusDecoder.offer(speech)
    assert {:ok, _} = OpusDecoder.decode({:candidate, speech}, last)
    assert nil == OpusDecoder.offer(speech)
    assert {:ok, expected} = OpusDecoder.decode(reference, last)
    assert {:ok, ^expected} = OpusDecoder.decode(room, last)
  end

  test "a window stops copying when the decoded frame exceeds its PCM capacity" do
    {:ok, speech} = OpusDecoder.new(48_000)
    [packet] = TestOpusPackets.encode(1, 1920)
    assert {:ok, pcm} = OpusDecoder.decode({:candidate, speech}, packet)
    assert byte_size(pcm) == 3840
    assert nil == OpusDecoder.offer(speech)
  end

  defp publish(decoder, packet) do
    {:ok, pcm} = OpusDecoder.decode({:candidate, decoder}, packet)
    {window, position} = OpusDecoder.offer(decoder)
    {window, position, pcm}
  end
end
