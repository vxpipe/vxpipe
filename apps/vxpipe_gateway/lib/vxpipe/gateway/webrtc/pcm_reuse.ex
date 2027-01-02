defmodule Vxpipe.Gateway.WebRTC.PCMReuse do
  @moduledoc false

  alias Vxpipe.Gateway.WebRTC.OpusDecoder

  # Wrap the decoder for this invocation only. A candidate reserves one
  # bounded slot. It becomes readable only after the speech handoff.
  def prepare(%{normalizer: :linear16, decoder: decoder, output: output} = input, frame, true)
      when output.sample_rate in [16_000, 48_000] and is_reference(frame.source_epoch),
      do: %{input | decoder: {:candidate, decoder}}

  def prepare(input, _frame, _enabled?), do: input

  def offer(%{decoder: {:candidate, decoder}, output: output}) do
    case OpusDecoder.offer(decoder) do
      {window, position} -> {window, position, output.sample_rate}
      nil -> nil
    end
  end

  def offer(_input), do: nil

  # A pipeline is private to one validated connection, track and policy
  # interval. Start sharing only at the first packet of both decoders.
  def admit(binding, {window, position, rate} = offer, rate, epoch) when is_reference(epoch) do
    if matches?(binding, window, epoch, position) do
      {{window, epoch, position + 1}, {window, position}}
    else
      disable(binding, offer)
    end
  end

  def admit(binding, offer, _rate, _epoch), do: disable(binding, offer)

  @doc false
  def matches?(:fresh, _window, _epoch, 1), do: true
  def matches?({window, epoch, position}, window, epoch, position), do: true
  def matches?(_binding, _window, _epoch, _position), do: false

  defp disable(binding, offer) do
    if is_tuple(binding), do: retire(binding)
    retire(offer)
    {:independent, nil}
  end

  def retire({window, _, _}), do: OpusDecoder.retire(window)
  def retire(nil), do: :ok
end
