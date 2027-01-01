defmodule Vxpipe.CallEngine.Capability.TextToSpeech.Interruption do
  @moduledoc false

  alias Vxpipe.CallEngine.Speech.PlaybackText

  def segments(current, cancellation) do
    [{request, ms} | rest] = cancellation.interrupted
    fallback = confirmed(current)

    result =
      cond do
        not cancellation.playback_known? ->
          fallback

        current.receipt_pending? and fallback != :no_cut ->
          {:pending, current.handle.ref, fallback}

        current.receipt_pending? ->
          {:pending, current.handle.ref}

        true ->
          cut(current, request, Map.get(cancellation, :played_ms, ms), fallback)
      end

    if result == :no_cut, do: cancellation.interrupted, else: [{request, ms, result} | rest]
  end

  def terminal(state) do
    if state.current.receipt_pending? and not state.cancellation.discarded? do
      current = state.current
      result = cut(current, current.request, state.cancellation.played_ms, confirmed(current))
      send(state.owner, {:vxpipe_tts_receipt, self(), current.handle.ref, result})
    end
  end

  # Once cancellation is acknowledged the room already has the fallback.
  # Resolve any pending receipt before the capability is retired.
  def failure(%{cancellation: %{discarded?: true}}), do: :ok
  def failure(%{cancellation: %{accepted?: true}} = state), do: terminal(state)
  def failure(state), do: partial(state.owner, state.current)

  def partial(owner, current) do
    case confirmed(current) do
      :no_cut -> :ok
      cut -> send(owner, {:vxpipe_tts_partial, self(), current.request, cut})
    end
  end

  defp confirmed(%{prefix_bytes: size, utterance: utterance} = current) when size > 0 do
    prefix = binary_part(current.request.text, 0, size)

    case PlaybackText.confirmed_prefix(prefix, utterance.text) do
      "" -> :no_cut
      text -> {:cut, text, :playback}
    end
  end

  defp confirmed(_current), do: :no_cut

  defp cut(current, request, ms, fallback) do
    utterance = Map.get(current, :utterance, request)

    case PlaybackText.cut(current.timing, utterance.text, ms) do
      :no_cut ->
        fallback

      {:cut, "", _} when fallback != :no_cut ->
        fallback

      {:cut, "", basis} ->
        {:cut, "", basis}

      {:cut, heard, basis} ->
        prefix = binary_part(request.text, 0, Map.get(current, :prefix_bytes, 0))
        delivered = prefix <> heard

        if heard == utterance.text and byte_size(delivered) < byte_size(request.text) do
          remaining =
            binary_part(
              request.text,
              byte_size(delivered),
              byte_size(request.text) - byte_size(delivered)
            )

          {:cut, PlaybackText.confirmed_prefix(delivered, remaining), basis}
        else
          {:cut, delivered, basis}
        end
    end
  end
end
