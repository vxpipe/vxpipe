defmodule Vxpipe.Providers.Google.LiveInteractions do
  @moduledoc "JSON event codec for the Live Interactions WebSocket."
  alias Vxpipe.CallEngine.Speech.Offering
  alias Vxpipe.Providers.Google.Duplex
  @limit 262_144

  def start(config, nil) do
    tools =
      Enum.map(config.tools, fn tool ->
        %{
          type: "function",
          name: tool["name"],
          description: tool["description"],
          parameters: tool["parametersJsonSchema"]
        }
      end)

    JSON.encode!(%{
      event_type: "interaction.create",
      model: Offering.upstream(Duplex, config.model),
      store: false,
      system_instruction: instructions(config.system_prompt, config.opening),
      tools: tools,
      generation_config: %{
        speech_config: [%{voice: config.voice, language: config.language}],
        audio_config: %{input_stream: "audio/pcm;rate=16000"}
      }
    })
  end

  def start(_, id), do: JSON.encode!(%{event_type: "interaction.connect", id: id})
  def complete, do: JSON.encode!(%{event_type: "interaction.complete"})
  def audio(pcm), do: JSON.encode!(%{event_type: "input.audio.append", data: Base.encode64(pcm)})

  @doc false
  def speak_first?({:fixed, _}), do: true
  def speak_first?(:generated), do: true
  def speak_first?(nil), do: false

  defp instructions(prompt, opening) do
    if speak_first?(opening) do
      "Speak first as soon as the session starts, even if the caller is silent.\n\n" <>
        prompt <> "\n\nThe call is connected. Greet the user now" <> greeting(opening)
    else
      prompt <> "\nWait for the caller to speak before responding."
    end
  end

  defp greeting(:generated), do: " with a brief welcome, then wait for their reply."

  defp greeting({:fixed, text}),
    do: " with exactly these words, then wait for their reply.\n" <> text

  def result(id, name, value) when is_map(value) do
    encoded =
      JSON.encode!(%{
        event_type: "function_result",
        call_id: id,
        name: name,
        is_error: match?(%{"error" => _}, value),
        result: value
      })

    if byte_size(encoded) <= @limit, do: {:ok, encoded}, else: {:error, :invalid_tool_result}
  rescue
    _ -> {:error, :invalid_tool_result}
  end

  def result(_, _, _), do: {:error, :invalid_tool_result}

  def decode(payload) when is_binary(payload) and byte_size(payload) <= @limit do
    case JSON.decode(payload) do
      {:ok, %{"event_type" => type} = packet} when is_binary(type) -> event(type, packet)
      _ -> {:error, :invalid_event}
    end
  end

  def decode(_), do: {:error, :invalid_event}

  defp event("interaction.created", %{"interaction_id" => id})
       when is_binary(id) and byte_size(id) in 1..1024, do: {:ok, {:created, id}}

  defp event("interaction.connected", _), do: {:ok, :attached}
  defp event("interaction.requires_reconnection", _), do: {:ok, :rotate}

  defp event("interaction.status_update", %{"status" => "completed"} = packet),
    do: {:ok, {:completed, packet["usage"]}}

  defp event("interaction.status_update", %{"status" => status} = packet)
       when status in ["in_progress", "requires_action", "idle"],
       do: {:ok, {:status, packet["usage"]}}

  defp event("interaction.completed", packet), do: {:ok, {:completed, packet["usage"]}}

  defp event(type, _)
       when type in ["error", "interaction.cancelled", "interaction.status_update"],
       do: {:error, :provider_failed}

  defp event("output.audio.append", %{"data" => data}) when is_binary(data) do
    with {:ok, pcm} <- Base.decode64(data),
         true <- byte_size(pcm) in 2..131_072 and rem(byte_size(pcm), 2) == 0 do
      {:ok, {:audio, pcm}}
    else
      _ -> {:error, :invalid_event}
    end
  end

  defp event("output.transcript." <> action, %{"transcript_id" => id} = packet)
       when action in ["start", "delta", "stop"] and is_binary(id) and byte_size(id) in 1..256,
       do: {:ok, {:transcript, packet}}

  defp event("function_call", %{"call_id" => id, "name" => name, "arguments" => args})
       when is_binary(id) and byte_size(id) in 1..256 and is_binary(name) and
              byte_size(name) in 1..128 and is_map(args),
       do: {:ok, {:call, id, name, args}}

  defp event(type, _)
       when type in [
              "interaction.created",
              "function_call",
              "output.audio.append",
              "output.transcript.start",
              "output.transcript.delta",
              "output.transcript.stop"
            ],
       do: {:error, :invalid_event}

  defp event(_, _), do: {:ok, :ignore}
end
