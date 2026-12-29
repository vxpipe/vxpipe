defmodule Vxpipe.Providers.MorseCode.TTS do
  @moduledoc "Local Morse synthesis backed by the incremental encoder."
  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Speech.{LocalBinding, Models, Offering, Synthesis}
  alias Vxpipe.Providers.MorseCode.TTSSession

  @id "morse"

  def offerings,
    do:
      Offering.direct(:tts, :morse_code, __MODULE__, [
        Offering.entry(@id, Models.MorseTTS, :local, true)
      ])

  def speech_protocol,
    do: %{
      capability: :tts,
      session: TTSSession,
      auth: %LocalBinding{
        key: {:morse_code, @id, Models.MorseTTS, :local},
        implementation: Vxpipe.CallEngine.Provider.MorseCodeTTS.Session,
        usage_model: :morse_code
      },
      transport: :local,
      input: Models.MorseOptions,
      sample_rates: Config.sample_rates(),
      cache: {:morse_tts, 1},
      voice_catalog: :none,
      named_only: false,
      language_source: :none,
      timing: :untimed_control,
      provenance: :locally_measured,
      readiness: :initialized,
      completion: :encoded,
      interruption: :cancel
    }

  def models, do: Offering.models(__MODULE__)
  def settings(public), do: public.options

  def new(options) do
    with {:ok, offer} <- Offering.for_options(__MODULE__, options, @id),
         {:ok, public} <- Synthesis.validate(offer, options) do
      Synthesis.describe(offer, public, public.config)
    end
  end
end
