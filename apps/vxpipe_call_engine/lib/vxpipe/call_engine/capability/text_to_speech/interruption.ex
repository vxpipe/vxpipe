defmodule Vxpipe.CallEngine.Capability.TextToSpeech.Interruption do
  @moduledoc false

  alias Vxpipe.CallEngine.Speech.PlaybackText

  def segments(_, %{playback_known?: false} = cancellation), do: cancellation.interrupted

  def segments(current, cancellation) do
    [{request, ms} | rest] = cancellation.interrupted

    result =
      if current.receipt_pending?,
        do: {:pending, current.handle.ref},
        else: PlaybackText.cut(current.timing, request.text, ms)

    if result == :no_cut, do: cancellation.interrupted, else: [{request, ms, result} | rest]
  end

  def terminal(state) do
    if state.current.receipt_pending? and not state.cancellation.discarded? do
      current = state.current

      result =
        PlaybackText.cut(current.timing, current.request.text, state.cancellation.played_ms)

      send(state.owner, {:vxpipe_tts_receipt, self(), current.handle.ref, result})
    end
  end
end
