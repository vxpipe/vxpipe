defmodule Vxpipe.Gateway.WebRTC.PCMReuse do
  @moduledoc false

  alias Vxpipe.Gateway.WebRTC.OpusDecoder

  # 200 ms of jitter at 10 ms/packet plus four packets of slack. Only the
  # connection produces offers. The room decoder releases one credit per hit.
  @capacity 24
  @outstanding 1
  @stopped 2

  def new, do: :atomics.new(2, [])

  # Called by the decoder owner only after push_audio has returned. An
  # admission drop does not undo a successful decode.
  def offer(%{normalizer: :linear16, decoder: decoder, window: window}, frame, speech)
      when is_reference(frame.source_epoch) and speech.sample_rate in [16_000, 48_000] and
             byte_size(speech.payload) <= 1920 and byte_size(frame.payload) <= 1275 do
    with 0 <- :atomics.get(window, @stopped),
         used when used <= @capacity <- :atomics.add_get(window, @outstanding, 1),
         {:ok, position, copy} <- OpusDecoder.snapshot(decoder) do
      %{
        window: window,
        epoch: frame.source_epoch,
        position: position,
        copy: copy,
        rate: speech.sample_rate,
        packet: frame.payload,
        pcm: speech.payload
      }
    else
      _ ->
        stop(window)
        nil
    end
  end

  def offer(_input, _frame, _speech), do: nil

  def stop(window), do: :atomics.put(window, @stopped, 1)

  # One pipeline per validated source and policy interval. Bind the first
  # decoder here, before jitter can drop or reorder a packet. This also keeps
  # repeated speech resets from filling a stalled pipeline with new windows.
  def admit(
        history,
        %{window: window, epoch: epoch, rate: rate, position: n} = offer,
        %{source_epoch: epoch},
        rate
      ) do
    if matches?(history, window, epoch, n) do
      {{window, epoch, n + 1}, offer}
    else
      retire(history, offer)
    end
  end

  def admit(history, offer, _frame, _rate), do: retire(history, offer)

  @doc false
  def matches?(:fresh, _window, _epoch, 1), do: true
  def matches?({window, epoch, n}, window, epoch, n), do: true
  def matches?(_history, _window, _epoch, _position), do: false

  defp retire(history, offer) do
    if is_tuple(history), do: stop(elem(history, 0))
    if offer, do: stop(offer.window)
    {:independent, nil}
  end

  # Recheck the packet after parsing. Native restore checks the *room*
  # decoder position at consumption, even for byte-identical duplicates.
  def take(offer, decoder, packet) do
    with true <- packet == offer.packet,
         :ok <- OpusDecoder.restore(decoder, offer.copy) do
      :atomics.sub(offer.window, @outstanding, 1)
      {:ok, offer.pcm}
    else
      _ ->
        stop(offer.window)
        :miss
    end
  end
end
