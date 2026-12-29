defmodule Vxpipe.CallEngine.Speech.Protocols.Flux do
  @moduledoc "The acknowledged, sequenced Flux stream."
  @behaviour Vxpipe.CallEngine.Speech.STTProtocol
  alias Vxpipe.CallEngine.Provider.SpeechToText.Signal

  @maximum_message_bytes 262_144
  @maximum_request_id_bytes 128
  @maximum_transcript_bytes 65_536
  @maximum_trigger_bytes 64

  @impl true
  def features do
    %{
      readiness: :provider_acknowledged,
      endpointing: :provider_semantic,
      encodings: [:linear16, :opus],
      controls: [:force_end_turn, :eager_end, :resume],
      boundary: :forced,
      max_hints: :all
    }
  end

  def query(upstream, encoding, sample_rate, hints) do
    URI.encode_query(
      [encoding: Atom.to_string(encoding), model: upstream, sample_rate: sample_rate] ++
        Enum.map(hints, &{:language_hint, &1})
    )
  end

  def finalize_frame, do: JSON.encode!(%{"type" => "ForceEndTurn"})
  def close_frame, do: JSON.encode!(%{"type" => "CloseStream"})

  @impl true
  def init(_module, _wire, _settings), do: {:ok, nil}

  @impl true
  def audio(module, wire, audio), do: module.send_audio(wire, audio)

  @impl true
  def finalize(module, wire) do
    if function_exported?(module, :force_end_turn, 1),
      do: module.force_end_turn(wire),
      else: {:error, :unsupported_operation}
  end

  @impl true
  def close(module, wire), do: module.close(wire)

  @impl true
  def decode(payload, state) do
    case decode(payload) do
      {:ok, signal} -> {:ok, [signal], state}
      {:ignore, _} -> {:ok, [], state}
      error -> error
    end
  end

  def decode(payload) when is_binary(payload) do
    if byte_size(payload) > @maximum_message_bytes do
      {:error, :message_too_large}
    else
      case JSON.decode(payload) do
        {:ok, message} when is_map(message) -> decode_message(message)
        {:ok, _other} -> {:error, :invalid_message}
        {:error, _reason} -> {:error, :invalid_json}
      end
    end
  end

  @spec maximum_message_bytes() :: pos_integer()
  def maximum_message_bytes, do: @maximum_message_bytes

  defp decode_message(%{
         "type" => "Connected",
         "request_id" => request_id,
         "sequence_id" => sequence
       }) do
    if valid_bounded_string?(request_id, @maximum_request_id_bytes) and valid_sequence?(sequence) do
      {:ok,
       %Signal{
         kind: :connected,
         request_id: request_id,
         provider_sequence: sequence
       }}
    else
      {:error, :invalid_message}
    end
  end

  defp decode_message(
         %{
           "type" => "TurnInfo",
           "request_id" => request_id,
           "sequence_id" => sequence,
           "event" => event,
           "turn_index" => turn_index,
           "audio_window_start" => window_start,
           "audio_window_end" => window_end,
           "transcript" => transcript,
           "words" => words,
           "end_of_turn_confidence" => confidence
         } = message
       ) do
    with {:ok, kind} <- turn_kind(event),
         true <- valid_bounded_string?(request_id, @maximum_request_id_bytes),
         true <- valid_sequence?(sequence),
         true <- valid_sequence?(turn_index),
         true <- valid_number?(window_start),
         true <- valid_number?(window_end),
         true <- window_end >= window_start,
         {:ok, audio_duration_ms} <- audio_duration_ms(window_start, window_end),
         true <- valid_transcript?(transcript),
         true <- is_list(words),
         true <- valid_number?(confidence),
         {:ok, trigger} <- trigger(kind, message) do
      {:ok,
       %Signal{
         kind: kind,
         request_id: request_id,
         provider_sequence: sequence,
         provider_turn_index: turn_index,
         audio_duration_ms: audio_duration_ms,
         audio_window: {window_start, window_end},
         text: transcript,
         end_of_turn_confidence: confidence,
         trigger: trigger
       }}
    else
      {:ignore, :unknown_turn_event} -> {:ignore, :unknown_turn_event}
      _invalid -> {:error, :invalid_message}
    end
  end

  defp decode_message(%{
         "type" => "Error",
         "sequence_id" => sequence,
         "code" => code,
         "description" => description
       }) do
    if valid_sequence?(sequence) and
         valid_bounded_string?(code, Signal.maximum_provider_code_bytes()) and
         is_binary(description) do
      {:ok,
       %Signal{
         kind: :failed,
         provider_sequence: sequence,
         provider_code: code
       }}
    else
      {:error, :invalid_message}
    end
  end

  defp decode_message(%{"type" => type})
       when type in ["ConfigureSuccess", "ConfigureFailure"] do
    {:ignore, :configuration_message}
  end

  defp decode_message(%{"type" => type}) when type in ["Connected", "TurnInfo", "Error"] do
    {:error, :invalid_message}
  end

  defp decode_message(%{"type" => _type}), do: {:ignore, :unknown_message}
  defp decode_message(_message), do: {:error, :invalid_message}

  defp turn_kind("Update"), do: {:ok, :transcript_updated}
  defp turn_kind("StartOfTurn"), do: {:ok, :turn_started}
  defp turn_kind("EagerEndOfTurn"), do: {:ok, :eager_turn_ended}
  defp turn_kind("TurnResumed"), do: {:ok, :turn_resumed}
  defp turn_kind("EndOfTurn"), do: {:ok, :turn_ended}
  defp turn_kind(_event), do: {:ignore, :unknown_turn_event}

  defp trigger(:turn_ended, %{"trigger" => trigger}) do
    if valid_bounded_string?(trigger, @maximum_trigger_bytes) do
      {:ok, trigger}
    else
      {:error, :invalid_trigger}
    end
  end

  defp trigger(:turn_ended, _message), do: {:error, :missing_trigger}
  defp trigger(_kind, _message), do: {:ok, nil}

  defp valid_bounded_string?(value, maximum_bytes) do
    is_binary(value) and byte_size(value) > 0 and byte_size(value) <= maximum_bytes
  end

  defp valid_transcript?(value) do
    is_binary(value) and byte_size(value) <= @maximum_transcript_bytes
  end

  defp valid_sequence?(value), do: is_integer(value) and value >= 0
  defp valid_number?(value), do: is_number(value) and value >= 0

  defp audio_duration_ms(window_start, window_end) do
    milliseconds = round((window_end - window_start) * 1_000)

    if milliseconds >= 0,
      do: {:ok, milliseconds},
      else: {:error, :invalid_audio_window}
  end
end
