defmodule Vxpipe.CallEngine.LiveMiniMaxProbe do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.Socket

  alias Vxpipe.Providers.MiniMax.TTSRequest

  def new(owner, sample_rate),
    do: %{owner: owner, sample_rate: sample_rate, first: nil, format: %{}}

  @impl true
  def handle_frame({:text, body}, state) do
    case TTSRequest.decode(body, state.sample_rate) do
      {:ok, {:chunk, pcm, final, _timing}} -> chunk(state, body, pcm, final)
      {:ok, {:chunk, pcm, final}} -> chunk(state, body, pcm, final)
      {:ok, event} when event in ["sentence_start", "sentence_end"] -> {:ok, state}
      {:ok, event} when is_binary(event) -> report(state, {:probe_event, event})
      {:error, _} -> report(state, {:probe_failed, status(body)})
    end
  end

  @impl true
  def handle_disconnect(_, state), do: {:ok, state}

  # A timed continuation can carry the first audio and the format can arrive
  # separately. Only the final chunk permits task_finish.
  defp chunk(state, body, pcm, final) do
    first = state.first || first_audio(pcm)
    format = Map.merge(state.format, format(body))
    next = %{state | first: first, format: format}

    case {final, first} do
      {false, _} -> {:ok, next}
      {true, nil} -> report(next, {:probe_failed, :no_audio})
      {true, {bytes, at}} -> report(next, {:probe_event, {:audio, bytes, at, format}})
    end
  end

  defp first_audio(""), do: nil
  defp first_audio(pcm), do: {byte_size(pcm), System.monotonic_time(:millisecond)}

  defp format(body) do
    body
    |> JSON.decode!()
    |> Map.get("extra_info", %{})
    |> Map.take(~w(audio_format audio_channel audio_sample_rate))
  end

  defp status(body) do
    case JSON.decode(body) do
      {:ok, %{"base_resp" => %{"status_code" => n}}} when is_integer(n) and n != 0 -> n
      _ -> :invalid_response
    end
  end

  defp report(state, event) do
    send(state.owner, event)
    {:ok, state}
  end
end
