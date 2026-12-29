defmodule Vxpipe.CallEngine.Speech.RequestTTSProvider do
  @moduledoc "Private configuration and phrase validation for owned request TTS."
  alias Vxpipe.CallEngine.Speech.{Descriptor, NativeBinding, Offering, Synthesis}

  @callback request_configuration(struct()) ::
              {:ok, Descriptor.t(), module()} | {:error, :invalid_configuration}
  @callback validate_text(term()) :: :ok | {:error, :invalid_text}

  def configuration(session, config) do
    with {:ok, offer, settings} <- NativeBinding.public(:tts, session, config),
         {:request, driver} <- offer.protocol.speech_protocol().transport,
         {:ok, descriptor} <- session.configure(settings) do
      {:ok, descriptor, driver}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def transport(offer, options) do
    with {:request, default} <- offer.protocol.speech_protocol().transport,
         {:ok, [request_module: driver]} <- Keyword.validate(options, request_module: default),
         true <- driver?(offer.protocol, driver, offer.rules.timing) do
      {:ok, [request_module: driver]}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def driver?(protocol, driver, timing),
    do:
      Offering.implements?(driver, accepts?: 1, run: 3, timing: 0) and
        driver.accepts?(protocol) == true and Synthesis.request_timing?(timing, driver.timing())
end
