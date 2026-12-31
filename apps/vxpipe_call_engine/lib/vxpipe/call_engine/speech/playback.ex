defmodule Vxpipe.CallEngine.Speech.Playback do
  @moduledoc "Locally confirmed playback, measured relative to a request and its allocation."
  @enforce_keys [:request_ref, :request_played_ms, :session_played_ms]
  defstruct @enforce_keys
  @type t :: %__MODULE__{}

  @doc "Keep confirmed zero distinct from a missing terminal playback measurement."
  def receipt(ms) when is_integer(ms) and ms >= 0, do: {:ok, ms}
  def receipt(_), do: :unknown
end
