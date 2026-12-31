defmodule Vxpipe.Providers.MorseCode.STT do
  @moduledoc "Local Morse recognition, backed by the in-process decoder."
  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Speech.{LocalBinding, Models, Offering, Recognition}
  alias Vxpipe.Providers.MorseCode.STTSession

  @id "morse"

  def offerings,
    do:
      Offering.direct(:stt, :morse_code, __MODULE__, [
        Offering.entry(@id, Models.MorseSTT, :local, true)
      ])

  def speech_protocol,
    do: %{
      capability: :stt,
      session: STTSession,
      auth: %LocalBinding{
        key: {:morse_code, @id, Models.MorseSTT, :local},
        implementation: Vxpipe.CallEngine.Provider.MorseCodeSTT.Session,
        usage_model: :morse_code
      },
      transport: :local,
      input: Models.MorseOptions,
      controls: [:finite_input],
      buffered_input?: true,
      sample_rates: Config.sample_rates(),
      max_hints: 0,
      vad: true,
      boundary: {:direct, :morse_code, __MODULE__, [{@id, @id, Models.MorseSTT, :local}]},
      provenance: :locally_measured,
      readiness: :initialized,
      endpointing: :provider_gap
    }

  def models, do: Offering.models(__MODULE__)
  def settings(public), do: public.options

  def new(options) do
    with {:ok, offer} <- Offering.for_options(__MODULE__, options, @id),
         {:ok, public} <- Recognition.validate(offer, options) do
      Recognition.describe(offer, public, settings: public.config)
    end
  end
end
