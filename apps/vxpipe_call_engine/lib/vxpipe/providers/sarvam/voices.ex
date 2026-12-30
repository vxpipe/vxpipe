defmodule Vxpipe.Providers.Sarvam.Voices do
  @moduledoc "Bulbul v4 Flash personas from https://docs.sarvam.ai/api/api-guides-tutorials/text-to-speech/voices (2026-11-29)."
  alias Vxpipe.CallEngine.VoiceCatalog.Query
  alias Vxpipe.CallEngine.Speech.Models.Bulbul
  @voices Bulbul.voices()

  @styles @voices
          |> Enum.map(& &1.description)
          |> Enum.uniq()
          |> Enum.sort()
          |> Enum.map(&%{value: &1, label: String.capitalize(&1)})

  def filters, do: [%{key: "style", label: "Use case", type: "select", options: @styles}]
  def valid?(id), do: Bulbul.valid_voice?(:flash_v4, id)
  def list(%{model: "bulbul:v4-flash"}, query, _, _), do: Query.page(@voices, query)
  def get(%{model: "bulbul:v4-flash"}, id, _, _), do: {:ok, Bulbul.voice(id)}

  def preview(%{model: "bulbul:v4-flash"} = scope, id, %{"api_key" => key}, options) do
    if valid?(id) do
      request = %{
        model: scope.model,
        text: "Welcome to the voice preview.",
        language_code: "en-IN",
        speaker: id,
        output_audio_codec: "mp3"
      }

      with {:ok, body} <-
             Vxpipe.CallEngine.VoiceCatalog.HTTP.post(
               "https://api.sarvam.ai/text-to-speech",
               [{"api-subscription-key", key}],
               request,
               options
             ),
           %{"audios" => [encoded]} when is_binary(encoded) and encoded != "" <- body,
           {:ok, audio} <- Base.decode64(encoded) do
        {:ok, audio}
      else
        {:error, _} = error -> error
        _ -> {:error, :invalid_voice_catalog_response}
      end
    else
      {:error, :voice_not_found}
    end
  end
end
