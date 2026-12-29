defmodule Vxpipe.Providers.MorseCode.STS do
  @moduledoc "Local turn-based Morse conversation with a decoder and an encoder."
  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Speech.{LocalBinding, Models, Offering, TwoWay}
  alias Vxpipe.Providers.MorseCode.STSSession

  @id "morse"

  def offerings,
    do:
      Offering.direct(:sts, :morse_code, __MODULE__, [
        Offering.entry(@id, Models.MorseSTS, :local, true)
      ])

  def speech_protocol do
    %{
      capability: :sts,
      session: STSSession,
      auth: %LocalBinding{
        key: {:morse_code, @id, Models.MorseSTS, :local},
        implementation: Vxpipe.CallEngine.Provider.MorseCodeSTS.Session,
        usage_model: :morse_code
      },
      transport: :local,
      profile: STSSession.profile(),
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
