defmodule Vxpipe.CallEngine.Speech.CompleteSegmentProtocol do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.STTProtocol
  alias Vxpipe.CallEngine.Speech.SegmentProtocol

  @impl true
  def decode(payload, state) when byte_size(payload) <= 262_144 do
    case JSON.decode(payload) do
      {:ok, %{"kind" => "complete"} = frame} ->
        SegmentProtocol.decode(JSON.encode!(%{frame | "kind" => "final"}), state)

      {:ok, %{"kind" => kind}} when kind in ["partial", "pause", "ack"] ->
        SegmentProtocol.decode(payload, state)

      _ ->
        {:error, :invalid_message}
    end
  end

  def decode(_, _), do: {:error, :invalid_message}

  @impl true
  defdelegate init(module, wire, settings), to: SegmentProtocol
  @impl true
  defdelegate features(), to: SegmentProtocol
  @impl true
  defdelegate audio(module, wire, audio), to: SegmentProtocol
  @impl true
  defdelegate finalize(module, wire), to: SegmentProtocol
  @impl true
  defdelegate close(module, wire), to: SegmentProtocol
end
