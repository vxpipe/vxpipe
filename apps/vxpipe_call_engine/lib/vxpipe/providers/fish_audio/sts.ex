defmodule Vxpipe.Providers.FishAudio.STS do
  @moduledoc "Fish Audio conversational offerings and their protocol-specific defaults."
  alias Vxpipe.CallEngine.Speech.{Models, Offering}
  alias Vxpipe.Providers.FishAudio.{Live, Realtime}

  @mini "realtime-1-mini"
  @live "live-3"

  @doc false
  def realtime_id, do: @mini

  def offerings do
    host = %{provider: :fish_audio, capability: :sts, protocols: [Realtime, Live], limits: []}

    Offering.new(host, [protocol: Realtime], [
      Offering.entry(@mini, Models.FishRealtime, :mini_1, true),
      Offering.entry(@live, Models.FishLive, :live_3, false, protocol: Live)
    ])
  end

  def offerings(protocol) do
    with {:ok, all} <- offerings(), do: {:ok, Enum.filter(all, &(&1.protocol == protocol))}
  end

  def offering(Realtime, options), do: Offering.for_options(Realtime, options, @mini)
  def offering(Live, options), do: Offering.for_options(Live, options, @live)

  def models, do: Offering.models(__MODULE__)

  def configure(options) do
    with {:ok, offer} <- Offering.for_options(__MODULE__, options, @mini),
         do: offer.session.configure(options)
  end
end
