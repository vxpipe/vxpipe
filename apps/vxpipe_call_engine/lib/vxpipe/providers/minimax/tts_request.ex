defmodule Vxpipe.Providers.MiniMax.TTSRequest do
  @moduledoc "Decode MiniMax task events, mono PCM and optional word timing."
  alias Vxpipe.CallEngine.Speech.TimingSpans

  def decode(body, rate \\ 24_000)

  def decode(body, rate) when is_binary(body) and byte_size(body) <= 2_100_000 do
    with {:ok, message} when is_map(message) <- JSON.decode(body),
         %{"status_code" => 0} <- Map.get(message, "base_resp", %{"status_code" => 0}),
         true <- expected_format?(Map.get(message, "extra_info", %{}), rate) do
      signal(event(message), message)
    else
      _ -> {:error, :provider_failure}
    end
  end

  def decode(_, _), do: {:error, :provider_failure}

  defp event(%{"event" => event}), do: event
  defp event(%{"is_final" => final}) when is_boolean(final), do: "task_continued"
  defp event(_), do: nil

  defp expected_format?(metadata, rate) when is_map(metadata) do
    Map.get(metadata, "audio_format", "pcm") == "pcm" and
      Map.get(metadata, "audio_sample_rate", rate) == rate and
      Map.get(metadata, "audio_channel", 1) == 1
  end

  defp expected_format?(_, _), do: false

  defp signal(event, _)
       when event in [
              "connected_success",
              "task_started",
              "task_finished",
              "task_canceled",
              "task_flushed",
              "sentence_start",
              "sentence_end"
            ],
       do: {:ok, event}

  defp signal("task_continued", message) do
    with final when is_boolean(final) <- Map.get(message, "is_final", false),
         data when is_map(data) or is_nil(data) <- message["data"],
         hex when is_binary(hex) <- Map.get(data || %{}, "audio", ""),
         true <- byte_size(hex) <= 2_097_152 and (hex != "" or final),
         {:ok, pcm} <- Base.decode16(hex, case: :mixed),
         true <- rem(byte_size(pcm), 2) == 0 do
      case subtitle(message["data"]) do
        nil -> {:ok, {:chunk, pcm, final}}
        evidence -> {:ok, {:chunk, pcm, final, evidence}}
      end
    else
      _ -> {:error, :provider_failure}
    end
  end

  defp signal(_, _), do: {:error, :provider_failure}

  defp subtitle(%{"subtitle" => [entry]}), do: subtitle(%{"subtitle" => entry})

  defp subtitle(%{"subtitle" => %{"text_begin" => id, "timestamped_words" => words}})
       when is_integer(id) and id >= 0 do
    case TimingSpans.words(words, "time_begin", "time_end", :request_relative) do
      nil -> nil
      spans -> {:cumulative, id, spans}
    end
  end

  defp subtitle(_), do: nil
end
