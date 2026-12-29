defmodule Vxpipe.CallEngine.Speech.Models.Scribe do
  @moduledoc "Scribe recognition with primary and ordered secondary language hints."
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.Recognition

  @codes ~w(af am ar as ast az be bg bn bs ca ceb cs cy da de el en es et fa ff fi fil fr ga gl gu ha he hi hr hu hy id ig is it ja jv ka kea kk km kn ko ku ky lb lg ln lo lt luo lv mi mk ml mn mr ms mt my ne nl no nso ny oc or pa pl ps pt ro ru sd si sk sl sn so sr sv sw ta te tg th tr uk umb ur uz vi wo xh yue zh zu)
  @aliases ~w(afr amh ara asm aze bel ben bos bul cat ces cym dan deu ell eng est fas fin fra ful gle glg guj hau heb hin hrv hun hye ibo ind isl ita jav jpn kan kat kaz khm kir kor kur lao lav lin lit ltz lug mal mar mkd mlt mon mri msa mya nep nld nor nya oci ori pan pol por pus ron rus sin slk slv sna snd som spa srp swa swe tam tel tgk tha tur ukr urd uzb vie wol xho zho zul)
  @invalid {:error, :invalid_configuration}

  def variant(:realtime_v2), do: rules("Scribe v2 Realtime")
  def variant(:live_v3), do: rules("Scribe v3 Live")
  def variant(_), do: nil

  defp rules(name) do
    %Recognition{
      name: name,
      languages: @codes,
      aliases: @aliases,
      max_hints: :all,
      controls: [:force_end_turn, :frame_input],
      preference: :mandarin,
      input: __MODULE__,
      language_option: "language_code"
    }
  end

  # Call-level VAD does not change the provider's commit strategy.
  def selection(offer, selection) do
    hints = CapabilitySelection.languages(selection)
    input = selection.options

    with true <- Map.keys(input) -- ["language_code"] == [],
         true <- Recognition.valid_hints?(offer.rules, hints),
         {primary, secondary} <- List.pop_at(hints, 0, Map.get(input, "language_code")),
         true <- Map.get(input, "language_code", primary) == primary do
      {:ok,
       [
         model: offer.id,
         language_code: primary,
         secondary_languages: secondary,
         commit_strategy: :vad
       ]}
    else
      _ -> @invalid
    end
  end

  def public_options(offer, options) do
    with {:ok, opts} <-
           Keyword.validate(options,
             model: offer.id,
             encoding: :linear16,
             sample_rate: 16_000,
             language_code: nil,
             secondary_languages: [],
             commit_strategy: :manual
           ),
         true <- opts[:commit_strategy] in [:manual, :vad],
         true <- valid_group?(not is_nil(opts[:language_code]), opts[:secondary_languages] != []),
         true <- valid_languages?(offer.rules, opts[:language_code], opts[:secondary_languages]) do
      {:ok, Map.new(opts)}
    else
      _ -> @invalid
    end
  end

  @doc false
  def valid_group?(primary?, secondary?), do: primary? or not secondary?

  defp valid_languages?(_rules, nil, []), do: true

  # Saved single-code settings predate the language picker. A restricted
  # offering must still reject any code outside its own allowance.
  defp valid_languages?(%{languages: @codes, max_hints: :all}, code, []) when is_binary(code),
    do: Regex.match?(~r/\A[a-z]{2,3}\z/, code)

  defp valid_languages?(rules, primary, secondary) when is_list(secondary),
    do: Recognition.valid_hints?(rules, [primary | secondary])

  defp valid_languages?(_rules, _primary, _secondary), do: false
end
