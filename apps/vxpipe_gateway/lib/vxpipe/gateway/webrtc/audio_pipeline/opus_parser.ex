defmodule Vxpipe.Gateway.WebRTC.AudioPipeline.OpusParser do
  @moduledoc false

  use Membrane.Filter

  alias Membrane.{Buffer, Opus, RemoteStream}
  alias Membrane.Opus.Parser
  alias Vxpipe.Gateway.WebRTC.OpusDecoder

  def_input_pad(:input, accepted_format: %RemoteStream{content_format: Opus})
  def_output_pad(:output, accepted_format: Opus)

  @impl true
  def handle_init(ctx, _options), do: Parser.handle_init(ctx, %Parser{})

  @impl true
  def handle_stream_format(:input, format, ctx, state),
    do: Parser.handle_stream_format(:input, format, ctx, state)

  # The parser builds fresh buffers with duration metadata only. Never copy
  # an occurrence across a split, join or packet transformation.
  @impl true
  def handle_buffer(:input, buffer, ctx, state) do
    {actions, next} = Parser.handle_buffer(:input, buffer, ctx, state)

    case buffer.metadata do
      %{pcm_offer: offer} when state.queue == <<>> and next.queue == <<>> ->
        {preserve(actions, buffer.payload, offer), next}

      %{pcm_offer: {window, _position}} ->
        OpusDecoder.retire(window)
        {actions, next}

      _ ->
        {actions, next}
    end
  end

  defp preserve([stream_format: format, buffer: output], payload, offer),
    do: [stream_format: format] ++ preserve([buffer: output], payload, offer)

  defp preserve([buffer: {:output, [%Buffer{payload: payload} = packet]}], payload, offer) do
    metadata = Map.put(packet.metadata, :pcm_offer, offer)
    [buffer: {:output, [%{packet | metadata: metadata}]}]
  end

  defp preserve(actions, _payload, {window, _position}) do
    OpusDecoder.retire(window)
    actions
  end
end
