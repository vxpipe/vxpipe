defmodule Vxpipe.CallEngine.Speech.MultiSegmentProtocol do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.STTProtocol
  alias Vxpipe.CallEngine.Speech.SegmentProtocol
  @impl true
  def init(module, wire, %{language_hints: [hint]} = settings) do
    SegmentProtocol.begin_stream(module, wire, %{model: settings.upstream, language: hint})
  end

  def init(module, wire, settings), do: SegmentProtocol.init(module, wire, settings)

  @impl true
  defdelegate decode(payload, state), to: SegmentProtocol
  @impl true
  defdelegate features(), to: SegmentProtocol
  @impl true
  defdelegate audio(module, wire, audio), to: SegmentProtocol
  @impl true
  defdelegate finalize(module, wire), to: SegmentProtocol
  @impl true
  defdelegate close(module, wire), to: SegmentProtocol
end
