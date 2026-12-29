defmodule Vxpipe.CallEngine.Speech.Models.Bulbul do
  @moduledoc "Bulbul v4 Flash personas, language and synthesis limits."
  alias Vxpipe.CallEngine.Speech.Synthesis
  @external_resource Path.expand("../../../../../priv/sarvam_bulbul_v4_flash.tsv", __DIR__)
  @voices (for line <- File.stream!(@external_resource) do
             [id, name, style] = line |> String.trim() |> String.split("\t")

             %{
               id: id,
               name: name,
               description: style,
               attributes: [%{key: "style", label: "Use case", value: style}]
             }
           end)
  @by_id Map.new(@voices, &{&1.id, &1})

  def variant(:flash_v4) do
    %Synthesis{
      name: "Bulbul v4 Flash",
      voice_default: "shubh_enhi_ads",
      voice_names: Enum.map(@voices, & &1.id),
      named_only: true,
      sample_rate: 16_000,
      sample_rates: [16_000, 24_000],
      rate_option?: true,
      languages: ~w(hi-IN bn-IN ta-IN te-IN gu-IN kn-IN ml-IN mr-IN pa-IN or-IN en-IN),
      language_default: "en-IN",
      language_required?: true,
      preference: __MODULE__,
      timing: :untimed_socket
    }
  end

  def variant(_), do: nil

  defdelegate hints(preferences, locales),
    to: Vxpipe.CallEngine.Speech.ConversationLanguages,
    as: :indian_locale

  def voices, do: @voices
  def voice(id), do: Map.get(@by_id, id)

  def valid_voice?(:flash_v4, id), do: Map.has_key?(@by_id, id)
  def valid_voice?(_, _), do: false

  def validate_text(text) when is_binary(text) do
    if String.valid?(text) and String.trim(text) != "" and byte_size(text) <= 32_000,
      do: :ok,
      else: {:error, :invalid_text}
  end

  def validate_text(_text), do: {:error, :invalid_text}
end
