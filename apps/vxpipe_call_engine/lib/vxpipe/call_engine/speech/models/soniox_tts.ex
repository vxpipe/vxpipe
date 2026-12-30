defmodule Vxpipe.CallEngine.Speech.Models.SonioxTTS do
  @moduledoc "Soniox TTS v2 synthesis rules."
  alias Vxpipe.CallEngine.Speech.Synthesis

  def variant(:v2) do
    %Synthesis{
      name: "Soniox TTS v2",
      voice_default: "Adrian",
      sample_rate: 16_000,
      sample_rates: [8_000, 16_000, 24_000, 48_000],
      rate_option?: true,
      languages: Vxpipe.CallEngine.Speech.Models.SonioxLanguages.codes(),
      language_default: "en",
      language_required?: true,
      preference: __MODULE__,
      timing: :character
    }
  end

  def variant(_), do: nil

  def valid_voice?(:v2, id), do: Vxpipe.CallEngine.VoiceCatalog.Query.valid_id?(id)
  def valid_voice?(_, _), do: false

  def validate_text(text) when is_binary(text) and byte_size(text) <= 4000 do
    if String.valid?(text) and String.trim(text) != "" and String.length(text) <= 1000,
      do: :ok,
      else: {:error, :invalid_text}
  end

  def validate_text(_), do: {:error, :invalid_text}

  def hints(preferences, values) do
    Vxpipe.CallEngine.Speech.ConversationLanguages.resolve_supported(
      Enum.map(preferences, &language/1),
      values,
      false
    )
  end

  defp language(tag) do
    [base | subtags] = String.split(String.downcase(tag), "-")
    base = if base == "cmn", do: "zh", else: base
    scripts = Enum.filter(subtags, &(byte_size(&1) == 4))

    case base do
      "zh" ->
        if Enum.any?(subtags, &(&1 in ["tw", "hk", "mo", "hant"])) or scripts -- ["hans"] != [],
          do: "",
          else: base

      code when code in ["sr", "bs"] ->
        if scripts -- ["latn"] == [], do: base, else: ""

      "kk" ->
        if scripts -- ["cyrl"] == [], do: base, else: ""

      _ ->
        base
    end
  end
end
