defmodule Vxpipe.CallEngine.Speech.Models.FishS2 do
  @moduledoc "Fish S2 speech synthesis variants."
  alias Vxpipe.CallEngine.Speech.{Models.FishLanguages, Synthesis}

  def variant(:pro_2_1) do
    %Synthesis{
      name: "S2.1-Pro",
      voice_default: "9a9cf47702da476aa4629e2506d4a857",
      sample_rate: 16_000,
      sample_rates: [16_000, 24_000],
      rate_option?: true,
      languages: FishLanguages.codes(),
      language_default: "automatic",
      preference: __MODULE__,
      timing: :untimed_socket
    }
  end

  def variant(_), do: nil

  # Match exact locales. A language family alone is not a regional fallback.
  def hints(preferences, locales) do
    Enum.find_value(preferences, [], fn tag ->
      code = locale(tag)
      if code in locales, do: [code]
    end)
  end

  defp locale("cmn"), do: "zh"
  defp locale("cmn-" <> region), do: "zh-" <> region
  defp locale(tag), do: tag

  def valid_voice?(:pro_2_1, voice) when is_binary(voice),
    do: Regex.match?(~r/\A[0-9a-f]{32}\z/, voice)

  def valid_voice?(_, _), do: false

  def validate_text(text) when is_binary(text) do
    if String.valid?(text) and String.trim(text) != "" and byte_size(text) <= 4_000 and
         String.length(text) <= 1_000, do: :ok, else: {:error, :invalid_text}
  end

  def validate_text(_text), do: {:error, :invalid_text}
end
