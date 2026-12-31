defmodule Vxpipe.Console.FlowReviewLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Browser model for server-only caller inventory and PBX loop checks. A
  # recheck is authoritative only for the submitted connection and revision.
  def retain(known, unchanged, rechecked, _local_match),
    do: known and unchanged and not rechecked

  laws "a server-only hold survives unrelated edits without a local equivalent" do
    law(preserve(), expects: retain(true, true, false, false))
    law(corrected(match), expects: not retain(true, false, false, match))
    law(cleared(match), expects: not retain(true, true, true, match))
    law(absent(match), expects: not retain(false, true, false, match))
  end

  def can_publish(blocking, _recheck, _warnings), do: not blocking
  def can_dial(blocking, recheck, _warnings), do: not blocking and not recheck

  laws "a recheck can be retried without admitting a test on the unresolved draft" do
    law(retry(warnings), expects: can_publish(false, true, warnings))
    law(hold(warnings), expects: not can_dial(false, true, warnings))
    law(valid(warnings), expects: can_dial(false, false, warnings))
    law(block(recheck, warnings), expects: not can_publish(true, recheck, warnings))
  end

  # One scenario prices one agent. Inputs are resolved selections with known rates.
  # The same model in both roles still runs on two separate audio streams.
  def streams(_caller, nil, _selection), do: :unknown
  def streams(_caller, true, false), do: :unknown

  def streams(caller, required, _selection),
    do: if(caller, do: 1, else: 0) + if(required, do: 1, else: 0)

  laws "a minute includes the shared caller and only the active agent's required stream" do
    law(both(), expects: streams(true, true, true) == 2)
    law(only_output(), expects: streams(false, true, true) == 1)
    law(dormant(), expects: streams(true, false, true) == 1)
    law(optional(), expects: streams(false, false, false) == 0)
    law(no_inheritance(), expects: streams(true, true, false) == :unknown)
    law(unresolved(), expects: streams(true, nil, true) == :unknown)
  end

  # Model the applicability of a rate separately from its presence. A
  # priced speech request cannot borrow the number of Decisions requests.
  def priced(rates, applicable, requirements), do: rates and applicable and requirements

  laws "only complete example minutes have a price" do
    law(complete(), expects: priced(true, true, true))
    law(unsupported(), expects: not priced(true, false, true))
    law(unknown_requirement(), expects: not priced(true, true, false))
    law(incomplete(), expects: not priced(true, false, false))
    law(missing(applicable, requirements), expects: not priced(false, applicable, requirements))
  end

  def recording(known, requested, _other_edits), do: known and requested

  laws "recording advice follows the current request without losing saved evidence" do
    law(warn(edits), expects: recording(true, true, edits))
    law(disabled(edits), expects: not recording(true, false, edits))
    law(unconfirmed(edits), expects: not recording(false, true, edits))
  end

  # The editor supplies the effective choice and known consumers. A missing
  # or invalid recognition setting takes precedence over dependency advice.
  def advise(speech, selected, needed, error), do: speech and selected and needed and not error

  laws "only a configured speech flow with a confirmed dependency needs recognition advice" do
    law(mixed(), expects: advise(true, true, true, false))
    law(ordinary(), expects: not advise(false, true, true, false))
    law(native(), expects: not advise(true, true, false, false))
    law(absent_model(), expects: not advise(true, false, true, false))
    law(error_first(), expects: not advise(true, true, true, true))
  end
end
