defmodule Vxpipe.CallEngine.Speech.SegmentProtocol do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.STTProtocol

  @impl true
  def features do
    %{
      readiness: :initialized,
      endpointing: :provider_gap,
      encodings: [:linear16],
      controls: [],
      boundary: :independent_segments,
      max_hints: 1
    }
  end

  @impl true
  def init(module, wire, settings), do: begin_stream(module, wire, %{model: settings.upstream})

  def begin_stream(module, wire, fields) do
    with :ok <- module.begin_stream(wire, JSON.encode!(fields)), do: {:ok, nil}
  end

  @impl true
  def decode(payload, state) when byte_size(payload) <= 262_144 do
    case JSON.decode(payload) do
      {:ok, %{"kind" => "ack", "request" => id}} when is_binary(id) and byte_size(id) in 1..256 ->
        {:ok, [{:acknowledged, id}], state}

      {:ok, %{"kind" => "ack"}} ->
        {:ok, [], state}

      {:ok, %{"key" => <<key>>, "kind" => "pause"}} when key in ?A..?Z ->
        {:ok, [{:pause, key}], state}

      {:ok, %{"key" => <<key>>, "kind" => kind, "text" => text}}
      when key in ?A..?Z and kind in ["partial", "final"] and is_binary(text) ->
        {:ok, [{:segment, key, text, kind == "final"}], state}

      _ ->
        {:error, :invalid_message}
    end
  end

  def decode(_, _), do: {:error, :invalid_message}
  @impl true
  def audio(module, wire, audio), do: module.send_audio(wire, audio)
  @impl true
  def finalize(_, _), do: {:error, :unsupported_operation}
  @impl true
  def close(module, wire), do: module.close(wire)
end
