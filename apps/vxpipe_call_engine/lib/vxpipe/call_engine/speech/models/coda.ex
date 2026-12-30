defmodule Vxpipe.CallEngine.Speech.Models.Coda do
  @moduledoc """
  Matches Coda language hints to the selected speaker. The static snapshot
  comes from https://users.rime.ai/data/voices/voice_details.json.
  https://docs.rime.ai/docs/voices-coda.md lists voices withheld for correction.
  """

  alias Vxpipe.CallEngine.Speech.{ConversationLanguages, Synthesis}

  @external_resource Path.expand("../../../../../priv/rime_coda_speakers.json", __DIR__)
  @languages for {lang, speakers} <- JSON.decode!(File.read!(@external_resource)),
                 speaker <- speakers,
                 into: %{},
                 do: {speaker, lang}

  # Documented but withheld pending a catalog correction; omit hints.
  @withheld MapSet.new(~w(alfhild pola potrero solana yukiko))

  @default "astra"

  def variant(:coda) do
    %Synthesis{
      name: "Coda",
      voice_parameter: :speaker,
      voice_default: @default,
      sample_rate: 16_000,
      sample_rates: [8_000, 16_000, 24_000, 48_000],
      rate_option?: true,
      languages: ~w(en es fr pt de ja ar hi it nl),
      language_default: "en",
      preference: __MODULE__,
      timing: :estimated_word
    }
  end

  def variant(_), do: nil

  def valid_voice?(:coda, speaker) when is_binary(speaker) and byte_size(speaker) in 1..128,
    do: Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_-]*\z/, speaker)

  def valid_voice?(_, _), do: false

  def valid_text?(text),
    do:
      is_binary(text) and byte_size(text) <= 4_000 and String.valid?(text) and
        String.trim(text) != "" and String.length(text) <= 1_000

  def hints(preferences, values, speaker) do
    case Map.get(@languages, speaker) do
      nil ->
        []

      language ->
        if language not in values or MapSet.member?(@withheld, speaker),
          do: [],
          else: ConversationLanguages.resolve_supported(preferences, [language], false)
    end
  end
end
