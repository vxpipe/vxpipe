defmodule Vxpipe.Providers.MorseCode.DuplexSTS do
  @moduledoc "Explicit-only local Morse duplex session with continuous audio."
  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Speech.{LocalBinding, Models, Offering, TwoWay}
  alias Vxpipe.Providers.MorseCode.DuplexSTSSession

  @id "morse-duplex"

  def offerings,
    do:
      Offering.direct(:sts, :morse_code, __MODULE__, [
        Offering.entry(@id, Models.MorseSTS, :duplex, true)
      ])

  def speech_protocol do
    %{
      capability: :sts,
      session: DuplexSTSSession,
      auth: %LocalBinding{
        key: {:morse_code, @id, Models.MorseSTS, :duplex},
        implementation: Vxpipe.CallEngine.Provider.MorseCodeDuplex.Session,
        usage_provider: :morse_code_duplex,
        usage_model: :morse_code
      },
      transport: :local,
      profile: DuplexSTSSession.profile(),
      sample_rates: Config.sample_rates()
    }
  end

  def models, do: Offering.models(__MODULE__)
  def settings(descriptor), do: Map.to_list(descriptor.settings)

  def new(options) do
    with {:ok, offer} <- Offering.for_options(__MODULE__, options, @id),
         do: TwoWay.configure(offer, options)
  end
end
