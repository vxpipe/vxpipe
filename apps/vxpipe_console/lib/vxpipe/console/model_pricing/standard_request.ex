defmodule Vxpipe.Console.ModelPricing.StandardRequest do
  @moduledoc """
  Reduce a models.dev condition for ordinary calls outside the batch API.
  Leave the time predicates for PricePeriod. Never guess a usage threshold.
  """

  @tiers ~w(flex priority fast ultrafast standby)
  @usage ~w(region context duration megapixels input_images thinking resolution quality
            aspect_ratio generate_audio mode input_video fps steps search_context_size
            speaker_labels keyterms_prompt domain websocket style voice_control)

  def time_rule(rule) do
    case simplify(rule) do
      true -> if contains_time?(rule), do: :always, else: :skip
      value when value in [false, :usage] -> :skip
      remaining -> remaining
    end
  end

  defp contains_time?(rule) when is_map(rule) do
    Enum.any?(rule, fn
      {key, parts} when key in ["all", "any"] and is_list(parts) ->
        Enum.any?(parts, &contains_time?/1)

      {"not", part} ->
        contains_time?(part)

      {key, _} ->
        key in ~w(date utc_days utc_hours holiday)
    end)
  end

  defp contains_time?(_), do: false

  # Sibling predicates are conjunctive, as are the terms of an explicit all.
  defp simplify(rule) when is_map(rule) and map_size(rule) > 0,
    do: group(:siblings, Enum.map(rule, &predicate/1))

  defp simplify(_), do: :variable

  defp predicate({"batch", %{"equals" => batch} = op})
       when map_size(op) == 1 and is_boolean(batch),
       do: not batch

  defp predicate({"service_tier", %{"equals" => tier} = op})
       when map_size(op) == 1 and tier in @tiers,
       do: false

  defp predicate({"service_tier", %{"in" => [_ | _] = tiers} = op}) when map_size(op) == 1,
    do: if(Enum.all?(tiers, &(&1 in @tiers)), do: false, else: :variable)

  defp predicate({"not", part}) do
    case simplify(part) do
      value when is_boolean(value) -> not value
      rule when is_map(rule) -> %{"not" => rule}
      :usage -> if contains_time?(part), do: :variable, else: :usage
      :variable -> :variable
    end
  end

  defp predicate({key, [_ | _] = parts}) when key in ["all", "any"],
    do: group(key, Enum.map(parts, &simplify/1))

  defp predicate({key, _}) when key in @usage, do: :usage
  defp predicate({key, value}), do: %{key => value}

  defp group(key, terms) do
    # One true branch decides an OR. One false branch decides an AND.
    decisive = key == "any"
    remaining = Enum.reject(terms, &is_boolean/1)

    cond do
      decisive in terms -> decisive
      remaining == [] -> not decisive
      key != "any" and :usage in remaining -> :usage
      Enum.all?(remaining, &(&1 == :usage)) -> :usage
      # A usage OR time rule may apply even outside the known time window.
      not Enum.all?(remaining, &is_map/1) -> :variable
      true -> combine(key, remaining)
    end
  end

  defp combine(_, [only]), do: only

  defp combine(:siblings, parts) do
    fields = Enum.flat_map(parts, &Map.to_list/1)
    result = Map.new(fields)
    if map_size(result) == length(fields), do: result, else: :variable
  end

  defp combine(key, parts), do: %{key => parts}
end
