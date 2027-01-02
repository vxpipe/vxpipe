defmodule Vxpipe.Gateway.Media.OpusMonoDecoder do
  @moduledoc false

  use Membrane.Filter

  alias Membrane.{Buffer, Opus, RawAudio}
  alias Vxpipe.Gateway.WebRTC.{OpusDecoder, PCMReuse}

  def_options(sample_rate: [spec: pos_integer(), default: 48_000])

  def_input_pad(:input, accepted_format: Opus, flow_control: :auto)

  def_output_pad(:output,
    accepted_format:
      %RawAudio{
        sample_format: :s16le,
        sample_rate: rate,
        channels: 1
      }
      when rate in [16_000, 48_000],
    flow_control: :auto
  )

  @impl true
  def handle_init(_context, options) do
    {:ok, decoder} = OpusDecoder.new(options.sample_rate)
    {[], %{decoder: decoder, sample_rate: options.sample_rate}}
  end

  @impl true
  def handle_stream_format(:input, %Opus{}, _context, state) do
    format = %RawAudio{sample_format: :s16le, sample_rate: state.sample_rate, channels: 1}
    {[stream_format: {:output, format}], state}
  end

  @impl true
  def handle_buffer(:input, %Buffer{} = buffer, _context, state) do
    {offer, metadata} = Map.pop(buffer.metadata, :pcm_offer)
    buffer = %{buffer | metadata: metadata}

    case decode(state.decoder, buffer.payload, offer) do
      {:ok, payload} -> {[buffer: {:output, %{buffer | payload: payload}}], state}
      {:error, :invalid_packet} -> {[], state}
    end
  end

  defp decode(decoder, packet, nil), do: OpusDecoder.decode(decoder, packet)

  defp decode(decoder, packet, offer) do
    case PCMReuse.take(offer, decoder, packet) do
      {:ok, _pcm} = reused -> reused
      :miss -> OpusDecoder.decode(decoder, packet)
    end
  end
end
