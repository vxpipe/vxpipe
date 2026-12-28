defmodule Vxpipe.Providers.Google.Speech do
  @moduledoc "Google conversational models and their protocol-specific sessions."
  alias Vxpipe.Providers.Google.{DuplexSession, STSSession}

  def models, do: STSSession.models() ++ DuplexSession.models()
  def session("gemini-live-duplex-1"), do: DuplexSession
  def session(_), do: STSSession

  def configure(options) do
    if Keyword.keyword?(options),
      do: session(Keyword.get(options, :model)).configure(options),
      else: {:error, :invalid_configuration}
  end
end
