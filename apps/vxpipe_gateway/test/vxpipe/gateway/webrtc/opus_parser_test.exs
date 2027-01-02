defmodule Vxpipe.Gateway.WebRTC.AudioPipeline.OpusParserTest do
  use ExUnit.Case, async: true

  alias Membrane.{Buffer, Opus}
  alias Vxpipe.Gateway.WebRTC.AudioPipeline.OpusParser
  alias Vxpipe.Gateway.WebRTC.PCMReuse

  @format %Opus{channels: 1, self_delimiting?: true}
  @ctx %{pads: %{output: %{stream_format: @format}}}

  setup do
    {[], initial} = OpusParser.handle_init(@ctx, nil)
    {[], state} = OpusParser.handle_stream_format(:input, @format, @ctx, initial)
    %{state: state}
  end

  test "only an unchanged single packet carries the occurrence with its duration", %{state: state} do
    {[buffer: {:output, [packet]}], _} = parse(state, <<0, 1, 42>>)
    assert %{pcm_offer: %{window: _}, duration: duration} = packet.metadata
    assert duration > 0
  end

  test "neither output of a split inherits the occurrence", %{state: state} do
    {[buffer: {:output, [a, b]}], _} = parse(state, <<0, 1, 42, 0, 1, 43>>)
    refute Map.has_key?(a.metadata, :pcm_offer)
    refute Map.has_key?(b.metadata, :pcm_offer)
  end

  test "a packet assembled from two inputs cannot borrow either occurrence", %{state: state} do
    {[], queued} = parse(state, <<0, 2, 42>>)
    {[buffer: {:output, [packet]}], _} = parse(queued, <<43>>)
    refute Map.has_key?(packet.metadata, :pcm_offer)
  end

  defp parse(state, payload) do
    buffer = %Buffer{payload: payload, metadata: %{pcm_offer: %{window: PCMReuse.new()}}}
    OpusParser.handle_buffer(:input, buffer, @ctx, state)
  end
end
