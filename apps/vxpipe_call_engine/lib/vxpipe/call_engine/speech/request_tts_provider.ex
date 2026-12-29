defmodule Vxpipe.CallEngine.Speech.RequestTTSProvider do
  @moduledoc "Private configuration and phrase validation for owned request TTS."
  alias Vxpipe.CallEngine.Speech.{Descriptor, Offering}

  @callback request_configuration(struct()) ::
              {:ok, Descriptor.t(), module()} | {:error, :invalid_configuration}
  @callback validate_text(term()) :: :ok | {:error, :invalid_text}

  def transport(offer, options) do
    with {:request, default} <- offer.protocol.speech_protocol().transport,
         {:ok, [request_module: driver]} <- Keyword.validate(options, request_module: default),
         true <- driver?(offer.protocol, driver) do
      {:ok, [request_module: driver]}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def driver?(protocol, driver),
    do: Offering.implements?(driver, accepts?: 1, run: 3) and driver.accepts?(protocol) == true
end
