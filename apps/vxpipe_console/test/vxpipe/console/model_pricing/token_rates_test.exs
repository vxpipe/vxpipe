defmodule Vxpipe.Console.ModelPricing.TokenRatesTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Console.ModelPricing.TokenRates

  @days ~w(mon tue wed thu fri)
  @hours [["01:00", "04:00"], ["06:00", "10:00"]]
  @weekday %{"utc_days" => %{"in" => @days}}
  @before %{"date" => %{"lt" => "2027-01-01"}}
  @after_date %{"date" => %{"gte" => "2027-01-01"}}

  test "a multiplier keeps both weekday windows, the holiday exception and the paired prices" do
    peak = Map.put(@weekday, "any", Enum.map(@hours, &window/1))
    exception = %{"holiday" => %{"equals" => "CN"}}
    schedule = %{"weekdays" => @days, "hours" => @hours}
    rule = Map.put(peak, "not", exception)

    assert price([multiplier(rule, 2)]) ==
             timed(0.3, 1.2, Map.put(schedule, "except_holiday", "CN"))

    assert price([multiplier(peak, 2)]) == timed(0.3, 1.2, schedule)
  end

  test "discounts apply to ordinary text tokens and end on an exclusive date" do
    discount = %{"text" => 0.5, "audio" => 0.5}
    assert price([multiplier(@before, discount)]) == timed(0.075, 0.3, %{"until" => "2027-01-01"})

    partial = %{"text" => %{"input" => %{"price" => 2, "cache" => %{"read" => 3}}}}
    assert price([multiplier(@before, partial)]) == timed(0.3, 0.6, %{"until" => "2027-01-01"})
    assert price([multiplier(@before, %{"audio" => 2})]) == tokens(0.15, 0.6)

    assert price([], [Map.put(override(@after_date, 0.15), "cache", %{"write" => 2})]) ==
             tokens(0.15, 0.6)
  end

  test "repeated directional overrides group the changed windows and omit base-price repeats" do
    windows = Enum.map(@hours, &Map.merge(@weekday, window(&1)))
    [first, second] = windows

    input = [
      override(%{"utc_days" => %{"in" => ~w(sat sun)}}, 0.15),
      override(Map.put(@weekday, "utc_hours", %{"lt" => "01:00"}), 0.15),
      override(first, 0.3),
      override(Map.merge(@weekday, window(["04:00", "06:00"])), 0.15),
      override(second, 0.3),
      override(Map.put(@weekday, "utc_hours", %{"gte" => "10:00"}), 0.15)
    ]

    output = Enum.map(windows, &override(&1, 1.2))
    assert price([], input, output) == timed(0.3, 1.2, %{"weekdays" => @days, "hours" => @hours})
  end

  test "overnight base overrides do not duplicate or mask a daytime rate" do
    night = %{
      "any" => [%{"utc_hours" => %{"gte" => "15:00"}}, %{"utc_hours" => %{"lt" => "01:00"}}]
    }

    day = window(["01:00", "15:00"])
    input = [override(night, 0.15), override(day, 0.30)]
    output = [override(night, 0.60), override(day, 1.20)]
    assert price([], input, output) == timed(0.3, 1.2, %{"hours" => [["01:00", "15:00"]]})
  end

  test "matching overrides apply before the multiplier, regardless of which direction changes" do
    assert price([multiplier(@after_date, 2)], [override(@after_date, 0.5)]) ==
             timed(1.0, 1.2, %{"from" => "2027-01-01"})

    assert price(
             [multiplier(@after_date, 2), multiplier(@after_date, %{"text" => %{"output" => 0}})],
             [override(@after_date, 0.5), override(@after_date, 0.15)]
           ) ==
             timed(0.3, 0, %{"from" => "2027-01-01"})
  end

  test "a missing direction stays unknown rather than being priced as zero" do
    cost = %{
      "text" => %{"input" => %{"price" => 2}, "output" => %{"price" => 3, "unit" => "image"}},
      "multipliers" => [multiplier(%{"utc_days" => %{"equals" => "sun"}}, 0.5)]
    }

    assert TokenRates.parse(cost) == %{
             "input_per_million_tokens" => 2,
             "schedule" => %{
               "period" => %{"weekdays" => ["sun"]},
               "rates" => %{"input_per_million_tokens" => 1}
             }
           }
  end

  test "keep time changes for regular calls when a rule excludes batch or a special tier" do
    for ordinary <- [
          %{"not" => %{"batch" => %{"equals" => true}}},
          %{"batch" => %{"equals" => false}},
          %{"not" => %{"service_tier" => %{"equals" => "ultrafast"}}},
          %{"not" => %{"service_tier" => %{"in" => ["flex", "priority"]}}}
        ] do
      rule = Map.merge(@after_date, ordinary)
      assert price([multiplier(rule, 2)]) == timed(0.3, 1.2, %{"from" => "2027-01-01"})
      assert price([], [override(rule, 0.3)]) == timed(0.3, 0.6, %{"from" => "2027-01-01"})

      assert price([multiplier(%{"all" => [ordinary, @weekday]}, 2)]) ==
               timed(0.3, 1.2, %{"weekdays" => @days})
    end
  end

  test "a Google non-batch change to cache writes alone leaves the ordinary price flat" do
    rule = %{"date" => %{"gte" => "2027-01-12"}, "not" => %{"batch" => %{"equals" => true}}}
    cache_write = Map.put(override(rule, 0.15), "cache", %{"write" => 1.875})
    assert price([], [cache_write]) == tokens(0.15, 0.6)
  end

  test "an impossible batch alternative leaves the date for standard calls" do
    batch = %{"batch" => %{"equals" => true}}

    assert price([multiplier(%{"any" => [@before, batch]}, 2)]) ==
             timed(0.3, 1.2, %{"until" => "2027-01-01"})
  end

  test "an alternative that always applies removes the time restriction for ordinary calls" do
    regular = %{"not" => %{"batch" => %{"equals" => true}}}
    rule = %{"any" => [@before, regular]}
    assert price([multiplier(rule, 2)]) == tokens(0.3, 1.2)

    assert price([multiplier(Map.merge(@weekday, rule), 2)]) ==
             timed(0.3, 1.2, %{"weekdays" => @days})
  end

  test "negating a required time and usage condition may match by time alone" do
    context = %{"context" => %{"gt" => 100}}
    rule = %{"not" => %{"all" => [@before, context]}}
    assert price([multiplier(rule, 2)])["schedule"] == "variable"
  end

  test "an alternative time or usage condition is uncertain for standard calls" do
    context = %{"context" => %{"gt" => 100}}
    choice = %{"any" => [@before, context]}
    assert price([multiplier(choice, 2)])["schedule"] == "variable"
    assert price([], [override(choice, 1)])["schedule"] == "variable"
  end

  test "ignore prices restricted to another service or usage context" do
    mixed = [
      Map.put(@before, "service_tier", %{"equals" => "ultrafast"}),
      Map.put(@after_date, "batch", %{"equals" => true}),
      Map.put(@after_date, "not", %{"batch" => %{"equals" => false}}),
      %{"not" => %{"region" => %{"equals" => "global"}}},
      %{"all" => [@weekday, %{"region" => %{"equals" => "us"}}]},
      %{"all" => [@before, %{"context" => %{"gt" => 100}}]}
    ]

    assert price(Enum.map(mixed, &multiplier(&1, 3)), Enum.map(mixed, &override(&1, 12))) ==
             tokens(0.15, 0.6)
  end

  test "an unsupported time on cache, reasoning or audio alone cannot affect text prices" do
    holiday = %{"holiday" => %{"equals" => "US"}}
    cache = %{"when" => holiday, "cache" => %{"read" => 0.1}}
    reasoning = %{"when" => holiday, "reasoning" => 5}
    audio = multiplier(holiday, %{"audio" => 3})

    assert price([audio], [cache], [reasoning]) == tokens(0.15, 0.6)
  end

  test "a later base-price reset inside a changed window cannot be silently discarded" do
    afternoon = window(["12:00", "16:00"])
    lunch = window(["12:00", "13:00"])
    changes = [override(afternoon, 0.3), override(lunch, 0.15)]
    assert price([], changes)["schedule"] == "variable"
    assert price([], Enum.reverse(changes)) == timed(0.3, 0.6, %{"hours" => [["12:00", "16:00"]]})
  end

  test "a rule covering every minute leaves no off-peak price" do
    week = %{"utc_days" => %{"in" => ~w(sun mon tue wed thu fri sat)}}
    every_hour = %{"any" => [window(["12:00", "24:00"]), window(["00:00", "12:00"])]}

    for period <- [week, every_hour, Map.merge(week, every_hour)] do
      assert price([multiplier(period, 2)]) == tokens(0.3, 1.2)
    end
  end

  test "unsupported or ambiguous times mark only that price as variable" do
    variable = Map.put(tokens(0.15, 0.6), "schedule", "variable")

    for condition <- [
          %{"holiday" => %{"equals" => "CN"}},
          %{"date" => %{"gte" => "2027-02-01", "lt" => "2027-03-01"}},
          %{"all" => [@after_date, @before]},
          %{"utc_hours" => %{"gte" => "25:71"}},
          %{"date" => %{"lt" => "2027-02-29"}},
          %{"utc_days" => %{"in" => ["xxx"]}},
          %{"all" => [@weekday, @before]},
          %{"any" => [@weekday, nil]},
          %{"any" => [window(["01:00", "06:00"]), window(["05:00", "07:00"])]},
          %{"utc_days" => %{"in" => @days}, "not" => %{"holiday" => %{"equals" => "ZZ"}}},
          %{"utc_hours" => %{"min_items" => 2}}
        ] do
      assert price([multiplier(condition, 2)]) == variable
    end

    assert price([multiplier(@before, -1)]) == variable
    assert price([], [], [override(@before, "free")]) == variable
    assert price([multiplier(@before, 2), multiplier(@weekday, 3)]) == variable
    assert price([multiplier(@before, 1.0e308), multiplier(@before, 1.0e308)]) == variable
    assert price([multiplier(@before, %{"text" => %{"input" => nil}})]) == variable
    assert price("bad rule") == variable
    assert price([], [nil]) == variable
  end

  defp price(multipliers, input \\ [], output \\ []) do
    text = %{
      "input" => %{"price" => 0.15, "overrides" => input},
      "output" => %{"price" => 0.6, "overrides" => output}
    }

    TokenRates.parse(%{"text" => text, "multipliers" => multipliers})
  end

  defp tokens(input, output),
    do: %{"input_per_million_tokens" => input, "output_per_million_tokens" => output}

  defp timed(input, output, period),
    do:
      Map.put(tokens(0.15, 0.6), "schedule", %{
        "period" => period,
        "rates" => tokens(input, output)
      })

  defp multiplier(condition, factor), do: %{"when" => condition, "factor" => factor}
  defp override(condition, price), do: %{"when" => condition, "price" => price}

  defp window([first, last]),
    do: %{"all" => [%{"utc_hours" => %{"gte" => first}}, %{"utc_hours" => %{"lt" => last}}]}
end
