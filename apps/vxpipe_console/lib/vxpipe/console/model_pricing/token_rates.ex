defmodule Vxpipe.Console.ModelPricing.TokenRates do
  @moduledoc """
  Standard text token rates from models.dev. Keep the two directions paired
  through each override and multiplier. A more complex schedule is variable.
  """

  alias Vxpipe.Console.ModelPricing.PricePeriod

  @units %{"input" => "input_per_million_tokens", "output" => "output_per_million_tokens"}
  @keys Map.values(@units)

  def parse(%{"text" => text} = cost) do
    base =
      for {direction, unit} <- @units,
          %{"price" => price} = entry <- [text[direction]],
          Map.get(entry, "unit", "token") == "token",
          is_number(price) and price >= 0,
          into: %{},
          do: {unit, price}

    changes =
      for {direction, unit} <- @units, Map.has_key?(base, unit), reduce: %{} do
        prices ->
          prices
          |> apply_rules(Map.get(text[direction], "overrides", []), base, unit, :override)
          |> apply_rules(Map.get(cost, "multipliers", []), base, unit, {:multiply, direction})
      end

    case schedule(changes, base) do
      nil ->
        base

      "variable" ->
        Map.put(base, "schedule", "variable")

      %{"period" => period, "rates" => rates} = schedule ->
        if PricePeriod.always?(period), do: rates, else: Map.put(base, "schedule", schedule)
    end
  end

  defp apply_rules(prices, rules, base, unit, action) when is_list(rules) do
    Enum.reduce(rules, prices, fn
      _, :variable ->
        :variable

      %{"when" => condition} = rule, acc ->
        with adjustment when adjustment != :unchanged <- change(rule, action),
             period when is_map(period) <- PricePeriod.parse(condition) do
          apply_price(acc, period, base, unit, adjustment)
        else
          :variable -> :variable
          _ -> acc
        end

      _, _ ->
        :variable
    end)
  end

  defp apply_rules(_, _, _, _, _), do: :variable

  # Cache, audio and reasoning adjustments do not change ordinary text rates.
  defp change(%{"price" => price}, :override), do: {:set, price}
  defp change(_, :override), do: :unchanged

  defp change(rule, {:multiply, direction}) do
    case factor(rule["factor"], ["text", direction, "price"]) do
      n when n == 1 -> :unchanged
      n -> {:scale, n}
    end
  end

  defp factor(n, _) when is_number(n), do: n
  defp factor(map, [key | rest]) when is_map(map), do: factor(Map.get(map, key, 1), rest)
  defp factor(_, _), do: nil

  defp apply_price(prices, period, base, unit, {action, n}) when is_number(n) and n >= 0 do
    rates = Map.get(prices, period, base)
    price = if action == :set, do: n, else: rates[unit] * n

    if price == base[unit] and masks_change?(prices, period, unit, price),
      do: :variable,
      else: Map.put(prices, period, Map.put(rates, unit, price))
  rescue
    ArithmeticError -> :variable
  end

  defp apply_price(_, _, _, _, _), do: :variable

  # A later override back to the base may carve a hole in a longer window.
  # Do not discard it as a redundant price and overstate that earlier window.
  defp masks_change?(prices, period, unit, price) do
    Enum.any?(prices, fn {prior, rates} ->
      prior != period and rates[unit] != price and PricePeriod.overlap?(prior, period)
    end)
  end

  defp schedule(:variable, _), do: "variable"

  defp schedule(prices, base) do
    prices
    |> Enum.reject(fn {_, rates} -> rates == base end)
    |> Enum.reduce(nil, &combine/2)
  end

  defp combine({period, rates}, nil), do: %{"period" => period, "rates" => rates}

  # OpenRouter repeats one changed pair for separate UTC windows.
  defp combine(
         {%{"hours" => hours} = a, rates},
         %{"period" => %{"hours" => other} = b, "rates" => rates} = schedule
       ) do
    period = Map.put(a, "hours", Enum.sort(hours ++ other))

    if Map.delete(a, "hours") == Map.delete(b, "hours") and PricePeriod.valid?(period),
      do: Map.put(schedule, "period", period),
      else: "variable"
  end

  defp combine(_, _), do: "variable"

  def valid?(%{"schedule" => schedule} = rates) do
    base = Map.delete(rates, "schedule")
    valid_prices?(base) and valid_schedule?(schedule, base)
  end

  def valid?(rates), do: valid_prices?(rates)

  defp valid_prices?(rates) do
    is_map(rates) and map_size(rates) > 0 and
      Enum.all?(rates, fn {key, value} -> key in @keys and is_number(value) and value >= 0 end)
  end

  defp valid_schedule?("variable", _), do: true

  defp valid_schedule?(%{"period" => period, "rates" => rates} = schedule, base) do
    map_size(schedule) == 2 and PricePeriod.valid?(period) and not PricePeriod.always?(period) and
      valid_prices?(rates) and Map.keys(rates) == Map.keys(base)
  end

  defp valid_schedule?(_, _), do: false
end
