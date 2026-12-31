defmodule Vxpipe.CallEngine.Speech.PlayedAudioTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Media.PlaybackDownsampler
  alias Vxpipe.CallEngine.Speech.PlayedAudio

  setup do
    origin = %{
      agent: "agent",
      listener: "caller",
      connection: "web-1",
      sink: self(),
      sequence: 17,
      output: make_ref(),
      turn: make_ref(),
      generation: 3,
      command: "start",
      correlation: "call",
      activation: make_ref(),
      audio_interval: 4,
      transcript_interval: 6
    }

    %{origin: origin}
  end

  test "a 2 s interruption of 10 s of agent PCM retains only the first 32,000 samples", %{
    origin: origin
  } do
    pcm = for i <- 1..160_000, into: <<>>, do: <<i::little-16>>
    buffer = capture(pcm, origin)
    assert {:ok, clipped} = PlayedAudio.played(buffer, origin, {:ok, 2_000}, 999)
    assert byte_size(clipped) == 64_000
    assert clipped == binary_part(pcm, 0, 64_000)
    assert :binary.referenced_byte_size(clipped) == 64_000
  end

  test "only local completion counts, excluding padding even inside a word", %{origin: origin} do
    pcm = :binary.copy(<<1, 0>>, 481)
    buffer = capture(pcm, origin)
    assert {:ok, ^pcm} = PlayedAudio.played(buffer, origin, {:ok, 40}, 999)
    assert {:ok, cut} = PlayedAudio.played(buffer, origin, {:ok, 20}, 999)
    assert cut == :binary.copy(<<1, 0>>, 320)
    assert :silent = PlayedAudio.played(buffer, origin, {:ok, 0}, 999)

    for unknown <- [:unknown, :ok, {:error, :wrong_turn}, {:ok, -1}, {:ok, 20.0}] do
      assert :unavailable = PlayedAudio.played(buffer, origin, unknown, 999)
    end
  end

  test "a second listener never lends its clock, grant, connection or output", %{origin: origin} do
    pcm = :binary.copy(<<0, 1>>, 960)
    first = capture(pcm, origin)
    other = %{origin | listener: "staff", connection: "web-2"}
    second = capture(pcm, other)
    assert {:ok, short} = PlayedAudio.played(first, origin, {:ok, 20}, 999)
    assert {:ok, ^pcm} = PlayedAudio.played(second, other, {:ok, 60}, 999)
    assert byte_size(short) == 640

    for field <- Map.keys(origin) do
      stale = Map.put(origin, field, make_ref())
      assert :unavailable = PlayedAudio.played(first, stale, {:ok, 60}, 999)
      dropped = PlayedAudio.append(first, stale, pcm, 500)
      assert :unavailable = PlayedAudio.played(dropped, origin, {:ok, 60}, 999)
    end
  end

  test "24 to 16 kHz conversion retains the submitted tail only on normal drain", %{
    origin: origin
  } do
    input = :binary.copy(<<200, 1>>, 1_440)
    {pcm, 0, filter} = PlaybackDownsampler.push(PlaybackDownsampler.new(), input)
    {tail, timestamp} = PlaybackDownsampler.finish(filter)
    assert byte_size(tail) > 0
    assert timestamp * 2 == byte_size(pcm)
    buffer = capture(pcm, origin)
    assert {:ok, interrupted} = PlayedAudio.played(buffer, origin, {:ok, 40}, 999)
    assert interrupted == binary_part(pcm, 0, 1_280)
    flushed = PlayedAudio.append(buffer, origin, tail, 501)
    assert {:ok, complete} = PlayedAudio.played(flushed, origin, {:ok, 60}, 999)
    assert complete == pcm <> tail
    assert byte_size(complete) == 1_920
  end

  test "expiry and revocation discard even a queued completion", %{origin: origin} do
    pcm = :binary.copy(<<9, 0>>, 960)
    buffer = capture(pcm, origin)
    assert :unavailable = PlayedAudio.played(buffer, origin, {:ok, 60}, 1_000)
    assert :unavailable = PlayedAudio.played(buffer, origin, {:ok, 60}, 1_001)
    assert :unavailable = PlayedAudio.append(buffer, origin, pcm, 1_000)
    assert :unavailable = PlayedAudio.append(buffer, nil, pcm, 500)
    assert nil == PlayedAudio.append(nil, origin, pcm, 500)
    assert nil == PlayedAudio.played(nil, origin, {:ok, 60}, 501)
  end

  test "a 15-second 48 kHz response exceeding the byte limit cannot yield a partial clip", %{
    origin: origin
  } do
    pcm = :binary.copy(<<1, 0>>, 48_000 * 15)
    assert :unavailable = buffer = capture(pcm, origin, 48_000)
    assert :unavailable = PlayedAudio.played(buffer, origin, {:ok, 20}, 999)
  end

  test "time and byte budgets bound different rates, and overflow discards all audio", %{
    origin: origin
  } do
    for {rate, max_samples} <- [{16_000, 30 * 16_000}, {48_000, 524_288}] do
      pcm = :binary.copy(<<255, 0>>, max_samples)
      buffer = capture(pcm, origin, rate)
      assert {:ok, ^pcm} = PlayedAudio.played(buffer, origin, {:ok, 30_000}, 999)
      assert :unavailable = PlayedAudio.append(buffer, origin, <<255, 0>>, 777)
      assert :unavailable = PlayedAudio.append(:unavailable, origin, <<0, 0>>, 778)
    end
  end

  defp capture(pcm, origin, rate \\ 16_000) do
    buffer = PlayedAudio.open(origin, rate, 1_000)
    chunks = for <<chunk::binary-size(640) <- pcm>>, do: chunk
    size = rem(byte_size(pcm), 640)
    rest = binary_part(pcm, byte_size(pcm) - size, size)
    frames = if size == 0, do: chunks, else: chunks ++ [rest]
    Enum.reduce(frames, buffer, &PlayedAudio.append(&2, origin, &1, 500))
  end
end
