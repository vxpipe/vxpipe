defmodule Vxpipe.Providers.Deepgram.Speech do
  @moduledoc "Deepgram selection and runtime-setting validation for CallEngine."

  alias Vxpipe.Providers.Deepgram

  def selection_options(:speech_to_text, model, input, languages) do
    {id, hints} = Deepgram.Recognition.selection(model, languages)

    with {:ok, offer} <- Deepgram.Recognition.offering(id) do
      Vxpipe.CallEngine.Speech.STTOffering.selection_options(offer, input, hints, false)
    end
  end

  def selection_options(_kind, _model, _input, _languages), do: {:error, :unsupported_capability}
end
