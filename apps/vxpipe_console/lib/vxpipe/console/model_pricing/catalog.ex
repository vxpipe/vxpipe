defmodule Vxpipe.Console.ModelPricing.Catalog do
  @moduledoc """
  Public base rates by exact Vxpipe provider, model ID and capability.
  Only installed providers participate. Prices never determine model availability.
  """

  alias Vxpipe.Providers.Registry

  @provider_ids %{"fireworks" => "fireworks-ai", "jev" => "typesafe"}
  @chat_apis ~w(chat-completions responses messages generate-content interactions)
  @decision_apis %{"google" => "gemini-decisions", "jev" => "systemone", "openai" => "decisions"}
  @text_rates %{"input" => "input_per_million_tokens", "output" => "output_per_million_tokens"}
  @language %{"llm" => :llm, "decisions" => :decisions}

  @speech %{"speech_to_text" => :stt, "text_to_speech" => :tts, "speech_to_speech" => :sts}
  @speech_units ~w(per_minute per_request per_thousand_characters
                   input_per_million_tokens output_per_million_tokens cached_input_per_million_tokens
                   audio_input_per_million_tokens audio_output_per_million_tokens)

  def parse(:models_dev, data) when is_map(data) do
    prices =
      for {provider, kinds} <- Registry.catalog(),
          source = Map.get(@provider_ids, provider, provider),
          %{"id" => ^source, "models" => models} when is_map(models) <- [data[source]],
          {id, %{"id" => model_id, "cost" => %{"text" => text}} = model} <- models,
          id == model_id and valid_id?(id) and is_map(text),
          rates = token_rates(text),
          map_size(rates) > 0,
          kind <- kinds,
          compatible?(kind, provider, model),
          into: %{} do
        {{provider, id, Atom.to_string(kind)}, rates}
      end

    if map_size(prices) > 0, do: {:ok, prices}, else: :error
  end

  def parse(:directory, %{"schema_version" => 1, "currency" => "USD", "providers" => providers})
      when is_map(providers) do
    prices =
      for {provider, kinds} <- Registry.catalog(),
          %{"models" => models} when is_map(models) <- [providers[provider]],
          {id, capabilities} <- models,
          valid_id?(id) and is_map(capabilities),
          {name, rates} <- capabilities,
          @speech[name] in kinds,
          valid_rates?(rates, @speech_units),
          into: %{} do
        {{provider, id, name}, rates}
      end

    {:ok, prices}
  end

  def parse(_, _), do: :error

  # A stored validator is only usable with the complete matching snapshot.
  def restore(source, rows) when is_list(rows) do
    {kinds, units} =
      case source do
        :models_dev -> {@language, Map.values(@text_rates)}
        :directory -> {@speech, @speech_units}
      end

    installed = Registry.catalog()

    prices =
      for [provider, id, kind, rates] <- rows,
          valid_id?(id),
          kinds[kind] in Map.get(installed, provider, []),
          valid_rates?(rates, units),
          into: %{} do
        {{provider, id, kind}, rates}
      end

    if map_size(prices) == length(rows) and (prices != %{} or source == :directory),
      do: {:ok, prices},
      else: :error
  end

  defp valid_id?(id), do: is_binary(id) and byte_size(id) in 1..512

  defp valid_rates?(rates, units) do
    is_map(rates) and map_size(rates) > 0 and
      Enum.all?(rates, fn {unit, price} ->
        unit in units and is_number(price) and price >= 0
      end)
  end

  # Some chat models also expose an explicit Decisions protocol.
  defp compatible?(:llm, _, %{"type" => "chat", "api" => apis}) when is_map(apis),
    do: Enum.any?(@chat_apis, &is_map(apis[&1]))

  defp compatible?(:decisions, provider, %{"type" => type, "api" => apis})
       when type in ["chat", "decision"] and is_map(apis),
       do: is_map(apis[@decision_apis[provider]])

  defp compatible?(_, _, _), do: false

  defp token_rates(text) do
    for {direction, unit} <- @text_rates,
        %{"price" => price} = entry <- [text[direction]],
        Map.get(entry, "unit", "token") == "token",
        is_number(price) and price >= 0,
        into: %{},
        do: {unit, price}
  end
end
