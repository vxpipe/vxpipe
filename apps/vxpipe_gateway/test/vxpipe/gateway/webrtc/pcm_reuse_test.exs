defmodule Vxpipe.Gateway.WebRTC.PCMReuseTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Gateway.TestOpusPackets
  alias Vxpipe.Gateway.WebRTC.AudioPipeline.OpusParser
  alias Vxpipe.Gateway.WebRTC.{OpusDecoder, PCMReuse}

  setup do
    {:ok, speech} = OpusDecoder.new(16_000)
    {:ok, room} = OpusDecoder.new(16_000)
    input = %{normalizer: :linear16, decoder: speech, window: PCMReuse.new()}
    [payload] = TestOpusPackets.encode(1)
    %{input: input, room: room, frame: %{payload: payload, source_epoch: make_ref()}}
  end

  test "a stalled room stops receiving snapshots after 24 offers", ctx do
    for n <- 1..24, do: assert(%{position: ^n} = offer(ctx))
    assert is_nil(offer(ctx))
    assert is_nil(offer(ctx))
  end

  test "a queued fragment stops further copies before the room decoder sees a packet", ctx do
    format = %Membrane.Opus{channels: 1, self_delimiting?: true}
    context = %{pads: %{output: %{stream_format: format}}}
    {[], initial} = OpusParser.handle_init(context, nil)
    {[], state} = OpusParser.handle_stream_format(:input, format, context, initial)
    buffer = %Membrane.Buffer{payload: <<0, 2, 42>>, metadata: %{pcm_offer: offer(ctx)}}
    assert {[], _} = OpusParser.handle_buffer(:input, buffer, context, state)
    assert is_nil(offer(ctx))
  end

  test "a changed packet cannot use PCM even at the expected position", ctx do
    candidate = offer(ctx)
    assert :miss = PCMReuse.take(candidate, ctx.room, <<0>>)
    assert is_nil(offer(ctx))
    {:ok, reference} = OpusDecoder.new(16_000)
    {:ok, expected} = OpusDecoder.decode(reference, ctx.frame.payload)
    assert {:ok, ^expected} = OpusDecoder.decode(ctx.room, ctx.frame.payload)
  end

  test "prior authorizations and new source epochs cannot be spliced", ctx do
    first = offer(ctx)
    assert {history, ^first} = PCMReuse.admit(:fresh, first, ctx.frame, 16_000)
    second = offer(ctx)
    other = %{ctx.frame | source_epoch: make_ref()}
    assert {:independent, nil} = PCMReuse.admit(history, second, other, 16_000)
    assert is_nil(offer(ctx))
  end

  test "a flowing room releases capacity throughout the call", ctx do
    for n <- 1..100 do
      assert %{position: ^n, pcm: pcm} = candidate = offer(ctx)
      assert {:ok, ^pcm} = PCMReuse.take(candidate, ctx.room, ctx.frame.payload)
    end
  end

  defp offer(%{input: input, frame: frame}) do
    {:ok, pcm} = OpusDecoder.decode(input.decoder, frame.payload)
    PCMReuse.offer(input, frame, %{sample_rate: 16_000, payload: pcm})
  end
end
