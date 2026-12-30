defmodule Vxpipe.Providers.Google.Speech do
  @moduledoc "Google conversational models and their protocol-specific sessions."
  alias Vxpipe.CallEngine.Speech.{Models.GeminiLive, Offering}
  alias Vxpipe.Providers.Google.{Duplex, STS}

  @direct_default "gemini-3.8-live"
  @duplex_default "gemini-live-duplex-1"

  if module = Application.compile_env(:vxpipe_call_engine, :google_test_sessions) do
    defdelegate selection_only(), to: module
  end

  def offerings do
    host = %{provider: :google, capability: :sts, protocols: [STS, Duplex], limits: []}

    Offering.new(host, [protocol: STS], [
      entry("gemini-live-1", :live_1),
      entry("gemini-4-live", :live_4),
      entry(@direct_default, :live_3_8),
      entry(@duplex_default, :duplex_1, protocol: Duplex)
    ])
  end

  defp entry(id, variant, settings \\ []),
    do: Offering.entry(id, GeminiLive, variant, recommended?(id), settings)

  @doc false
  def recommended?(id), do: id == "gemini-live-1"

  def offerings(protocol) do
    with {:ok, all} <- offerings(), do: {:ok, Enum.filter(all, &(&1.protocol == protocol))}
  end

  def offering(STS, options), do: Offering.for_options(STS, options, @direct_default)
  def offering(Duplex, options), do: Offering.for_options(Duplex, options, @duplex_default)

  def models, do: Offering.models(__MODULE__)

  def configure(options) do
    with {:ok, offer} <- Offering.for_options(__MODULE__, options, @direct_default),
         do: offer.session.configure(options)
  end
end
