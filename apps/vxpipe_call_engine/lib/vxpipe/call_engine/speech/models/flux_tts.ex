defmodule Vxpipe.CallEngine.Speech.Models.FluxTTS do
  @moduledoc "Flux synthesis selects English through the voice, with interruption receipts."
  alias Vxpipe.CallEngine.Speech.Synthesis

  def variant(:english) do
    %Synthesis{
      name: "Flux",
      voice_default: "hannah",
      voice_names:
        ~w(hannah kit alexis cliff sienna cole brooke colin gemma haley heather miles sean bree brittany bruce conor donovan drew elise jack kai kelsey maeve marcelo marcus meena meghan naveen paige priya rufus sharon tanner wade wes),
      voice_required?: true,
      sample_rate: 16_000,
      sample_rates: [8_000, 16_000, 24_000, 32_000, 44_100, 48_000],
      rate_option?: true,
      languages: ["en"],
      language_default: "en",
      preference: __MODULE__,
      timing: :receipt
    }
  end

  def variant(_), do: nil

  def hints(_, _), do: []
  def voice_label(voice), do: String.capitalize(voice)

  def valid_voice?(:english, voice) do
    is_binary(voice) and byte_size(voice) in 1..64 and
      Regex.match?(~r/\A[a-z][a-z0-9-]*\z/, voice) and not String.ends_with?(voice, "-")
  end
end
