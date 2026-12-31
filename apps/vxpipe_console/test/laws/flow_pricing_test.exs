defmodule Vxpipe.Console.FlowPricingLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Production always supplies an object, including while both workers are cold.
  def unavailable?(supplied, providers), do: not supplied or providers == 0

  laws "an empty price snapshot and an absent snapshot both have no prices" do
    law(absent(), expects: unavailable?(false, 0))
    law(empty_snapshot(), expects: unavailable?(true, 0))
    law(partial(), expects: not unavailable?(true, 1))
  end

  # A missing estimate is nil. A zero lower bound is an available price.
  def cost_heading(nil), do: :estimate_unavailable
  def cost_heading(_estimate), do: :estimated_ai_cost

  laws "the summary heading distinguishes missing and free estimates" do
    law(no_estimate(), expects: cost_heading(nil) == :estimate_unavailable)
    law(free_minute(), expects: cost_heading(0) == :estimated_ai_cost)
    law(priced_minute(), expects: cost_heading(19) == :estimated_ai_cost)
  end

  # A model row may represent a caller stream, named users, or both.
  def usage(true, true), do: :both
  def usage(true, false), do: :entire_call
  def usage(false, true), do: :named_users

  laws "a shared recognizer retains the caller scope independently of participant names" do
    law(caller_only(), expects: usage(true, false) == :entire_call)
    law(named_only(), expects: usage(false, true) == :named_users)
    law(caller_and_staff(), expects: usage(true, true) == :both)
  end

  # Each flag means a rate is present, including an explicit zero.
  def token_minute(input, output, assumed, covered),
    do: input and output and assumed and covered

  laws "a token estimate needs both rates and an assumption for every billable unit" do
    law(complete(), expects: token_minute(true, true, true, true))
    law(no_input(), expects: not token_minute(false, true, true, true))
    law(no_output(), expects: not token_minute(true, false, true, true))
    law(no_usage(), expects: not token_minute(true, true, false, true))
    law(other_charge(), expects: not token_minute(true, true, true, false))
  end

  # A period represents one compatible set of charges for the whole agent.
  def timed_minute(covered, understood, same_period), do: covered and understood and same_period

  laws "a timed minute needs a complete pair and a coherent price period" do
    law(time_pair(), expects: timed_minute(true, true, true))
    law(missing_direction(), expects: not timed_minute(false, true, true))
    law(unreadable_period(), expects: not timed_minute(true, false, true))
    law(incompatible_periods(), expects: not timed_minute(true, true, false))
  end

  # A standard call is outside batch and has no special tier. The second
  # argument describes the time predicate independently of the service guard.
  def rule(:other_only, _supported), do: :skip
  def rule(:regular_or_time, _supported), do: :flat
  def rule(:usage_or_time, _supported), do: :variable
  def rule(_ordinary, true), do: :scheduled
  def rule(_ordinary, false), do: :variable

  laws "only understood time changes for standard service can produce a scheduled price" do
    law(ordinary_time(), expects: rule(:time, true) == :scheduled)
    law(unknown_time(), expects: rule(:time, false) == :variable)
    law(another_tier(supported), expects: rule(:other_only, supported) == :skip)
    law(excludes_batch(), expects: rule(:except_other, true) == :scheduled)
    law(excluded_tier_unknown_time(), expects: rule(:except_other, false) == :variable)
    law(usage_or_time(supported), expects: rule(:usage_or_time, supported) == :variable)
    law(batch_or_time(), expects: rule(:other_or_time, true) == :scheduled)
    law(regular_or_time(supported), expects: rule(:regular_or_time, supported) == :flat)
  end

  # Compare UTC days independently of when the daily snapshot was fetched.
  def show_change?(scheduled, cutoff_reached), do: scheduled and not cutoff_reached

  laws "a proposed price change leaves the display when its UTC day arrives" do
    law(upcoming_change(), expects: show_change?(true, false))
    law(effective_change(), expects: not show_change?(true, true))
    law(flat_price(day), expects: not show_change?(false, day))
  end

  # A visible tab can resume with a new wall clock and an old timer.
  # These delays measure active timer time, independent of source refresh.
  def day_check_in(until_midnight) do
    if until_midnight < 60_000, do: until_midnight, else: 60_000
  end

  laws "the editor checks the UTC day within a minute or sooner at midnight" do
    law(last_millisecond(), expects: day_check_in(1) == 1)
    law(last_minute(), expects: day_check_in(60_000) == 60_000)
    law(suspended_at_noon(), expects: day_check_in(43_200_000) == 60_000)
  end

  # Model the source boundary for any exact, compatible, valid model rate.
  def listed(true, directory, _models_dev), do: directory
  def listed(false, _directory, models_dev), do: models_dev

  laws "a missing rate cannot be filled by the other source" do
    law(speech(other), expects: listed(true, true, other))
    law(language(other), expects: listed(false, other, true))
    law(no_speech(), expects: not listed(true, false, true))
    law(no_language(), expects: not listed(false, true, false))
  end

  # The worker owns both validator and snapshot. A failure invalidates both.
  def fresh(result, validator), do: result == :ok or (result == :not_modified and validator)

  laws "only a successful fetch or a validated snapshot may be used" do
    law(replace(v), expects: fresh(:ok, v))
    law(unchanged(), expects: fresh(:not_modified, true))
    law(no_cache(), expects: not fresh(:not_modified, false))
    law(clear(v), expects: not fresh(:unavailable, v))
  end

  # Age in whole milliseconds since the last accepted 200 or 304.
  def due?(available, age), do: not available or age >= 86_400_000

  laws "a valid response excludes another request for a full day" do
    law(cold(), expects: due?(false, 0))
    law(first_hour(), expects: not due?(true, 3_600_000))
    law(before_day(), expects: not due?(true, 86_399_999))
    law(day(), expects: due?(true, 86_400_000))
  end

  # A restart has no in-memory validator. Valid includes a complete,
  # source-compatible stored payload, even when the directory is empty.
  def restore?(valid, age), do: not due?(valid, age)

  laws "a restart never restores an expired or incompatible price snapshot" do
    law(reuse(), expects: restore?(true, 86_399_999))
    law(expired(), expects: not restore?(true, 86_400_000))
    law(incompatible(), expects: not restore?(false, 0))
  end

  # For one speech-to-speech agent, hold any shared caller rate fixed.
  def speech_minute(voice, needs_llm, llm), do: voice and (not needs_llm or llm)

  laws "a speech agent needs a price for every service it uses" do
    law(both(), expects: speech_minute(true, true, true))
    law(native(), expects: speech_minute(true, false, false))
    law(no_voice(), expects: not speech_minute(false, true, true))
    law(no_separate_llm(), expects: not speech_minute(true, true, false))
  end
end
