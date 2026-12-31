defmodule Vxpipe.Console.ModelPricing.PricePeriod do
  @moduledoc """
  A single UTC change date or a recurring set of UTC hours and weekdays.
  Keep the models.dev conditions we can describe without evaluating a calendar.
  """

  @weekdays ~w(mon tue wed thu fri sat sun)
  @day_order @weekdays |> Enum.with_index() |> Map.new()
  @all_day [["00:00", "24:00"]]
  @other_conditions ~w(service_tier region batch context duration megapixels input_images
                       thinking resolution quality aspect_ratio generate_audio mode input_video
                       fps steps search_context_size speaker_labels keyterms_prompt domain
                       websocket style voice_control)

  def parse(rule) when is_map(rule) do
    if other_service?(rule) do
      :skip
    else
      period = Map.new(rule, &field/1)
      if map_size(period) == map_size(rule) and valid?(period), do: period, else: :variable
    end
  end

  def parse(_), do: :variable

  # Filtering just the non-time part would apply e.g. an ultrafast-only
  # discount to every request on that date.
  defp other_service?(rule) when is_map(rule) do
    Enum.any?(rule, fn
      {key, parts} when key in ["all", "any"] and is_list(parts) ->
        Enum.any?(parts, &other_service?/1)

      {"not", part} ->
        other_service?(part)

      {key, _} ->
        key in @other_conditions
    end)
  end

  defp other_service?(_), do: false

  defp field({"date", %{"lt" => day} = op}) when map_size(op) == 1, do: {"until", day}
  defp field({"date", %{"gte" => day} = op}) when map_size(op) == 1, do: {"from", day}

  defp field({"utc_days", %{"equals" => day} = op}) when map_size(op) == 1,
    do: {"weekdays", [day]}

  defp field({"utc_days", %{"in" => days} = op}) when map_size(op) == 1 and is_list(days),
    do: {"weekdays", Enum.sort_by(days, &@day_order[&1])}

  defp field({"not", %{"holiday" => %{"equals" => code} = op} = except})
       when map_size(except) == 1 and map_size(op) == 1,
       do: {"except_holiday", code}

  defp field({"any", choices}) when is_list(choices),
    do: {"hours", choices |> Enum.map(&window/1) |> Enum.sort()}

  defp field({key, value}) when key in ["all", "utc_hours"],
    do: {"hours", [window(%{key => value})]}

  defp field(_), do: {:unsupported, nil}

  defp window(%{"all" => [a, b]} = rule) when map_size(rule) == 1 do
    case Enum.sort([bound(a), bound(b)]) do
      [{"gte", first}, {"lt", last}] -> [first, last]
      _ -> nil
    end
  end

  defp window(rule) do
    case bound(rule) do
      {"lt", last} -> ["00:00", last]
      {"gte", first} -> [first, "24:00"]
      _ -> nil
    end
  end

  defp bound(%{"utc_hours" => op} = rule)
       when map_size(rule) == 1 and map_size(op) == 1,
       do: hd(Map.to_list(op))

  defp bound(_), do: nil

  def valid?(%{"from" => day} = period) when map_size(period) == 1, do: date?(day)
  def valid?(%{"until" => day} = period) when map_size(period) == 1, do: date?(day)

  def valid?(period) when is_map(period) do
    (Map.has_key?(period, "weekdays") or Map.has_key?(period, "hours")) and
      Enum.all?(period, fn
        {"weekdays", [_ | _] = days} -> days == Enum.filter(@weekdays, &(&1 in days))
        {"hours", [_ | _] = hours} -> windows?(hours, "00:00")
        {"except_holiday", code} -> code in ~w(CN US CA)
        _ -> false
      end)
  end

  def valid?(_), do: false

  def always?(period) do
    Map.drop(period, ["weekdays", "hours"]) == %{} and
      Map.get(period, "weekdays", @weekdays) == @weekdays and
      full_day?(Map.get(period, "hours", @all_day), "00:00")
  end

  defp full_day?([], last), do: last == "24:00"
  defp full_day?([[first, last] | rest], first), do: full_day?(rest, last)
  defp full_day?(_, _), do: false

  def overlap?(%{"until" => last}, %{"from" => first}), do: first < last
  def overlap?(%{"from" => first}, %{"until" => last}), do: first < last

  def overlap?(a, b) do
    Enum.any?(Map.get(a, "weekdays", @weekdays), &(&1 in Map.get(b, "weekdays", @weekdays))) and
      Enum.any?(Map.get(a, "hours", @all_day), fn [first, last] ->
        Enum.any?(Map.get(b, "hours", @all_day), fn [start, stop] ->
          first < stop and start < last
        end)
      end)
  end

  defp date?(day) do
    is_binary(day) and byte_size(day) == 10 and match?({:ok, _}, Date.from_iso8601(day))
  end

  defp windows?([], _), do: true

  defp windows?([[first, last] | rest], earliest) do
    clock?(first) and (last == "24:00" or clock?(last)) and
      earliest <= first and first < last and windows?(rest, last)
  end

  defp windows?(_, _), do: false

  defp clock?(time) do
    is_binary(time) and byte_size(time) == 5 and
      match?({:ok, _}, Time.from_iso8601(time <> ":00"))
  end
end
