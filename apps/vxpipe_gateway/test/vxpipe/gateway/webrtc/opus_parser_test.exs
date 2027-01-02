defmodule Vxpipe.Gateway.WebRTC.AudioPipeline.OpusParserTest do
  use ExUnit.Case, async: true

  alias Membrane.{Buffer, RemoteStream}
  alias Vxpipe.Gateway.TestOpusPackets
  alias Vxpipe.Gateway.WebRTC.AudioPipeline.OpusParser
  alias Vxpipe.Gateway.WebRTC.OpusDecoder

  test "an incomplete parsed packet retires the window even without output" do
    [packet] = TestOpusPackets.encode(1)
    {:ok, speech} = OpusDecoder.new(16_000)
    {:ok, _pcm} = OpusDecoder.decode({:candidate, speech}, packet)
    {window, 1} = OpusDecoder.offer(speech)

    ctx = %{pads: %{output: %{stream_format: nil}}}
    {[], state} = OpusParser.handle_init(ctx, nil)
    {[], state} = OpusParser.handle_stream_format(:input, %RemoteStream{}, ctx, state)
    incomplete = %Buffer{payload: <<250>>, metadata: %{pcm_offer: {window, 1}}}
    assert {[], _state} = OpusParser.handle_buffer(:input, incomplete, ctx, state)

    assert {:ok, _} = OpusDecoder.decode({:candidate, speech}, packet)
    assert nil == OpusDecoder.offer(speech)
  end
end
