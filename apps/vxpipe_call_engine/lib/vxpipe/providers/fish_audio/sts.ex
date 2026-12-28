defmodule Vxpipe.Providers.FishAudio.STS do
  @moduledoc "Fish conversational model catalog and concrete session selection."
  alias Vxpipe.Providers.FishAudio.{LiveSession, RealtimeSession}

  def models, do: RealtimeSession.models() ++ LiveSession.models()
  def session("live-3"), do: LiveSession
  def session(_model), do: RealtimeSession

  def configure(options) do
    if Keyword.keyword?(options),
      do: session(Keyword.get(options, :model)).configure(options),
      else: {:error, :invalid_configuration}
  end
end
