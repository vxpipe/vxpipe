defmodule Vxpipe.Persistence.DialerStoreLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Persistence.Dialer.Store
  @moduletag :laws

  # Ownership, session, editor and flow matches are exercised against PostgreSQL.
  laws "only a live active connection may replace a previous result" do
    law(connected(), expects: Store.confirmation(:active, true, false) == :first)
    law(repeated(), expects: Store.confirmation(:active, true, true) == :confirmed)
    law(starting(past), expects: Store.confirmation(:starting, true, past) == :reject)
    law(lapsed(past), expects: Store.confirmation(:active, false, past) == :reject)
    law(ended(past), expects: Store.confirmation(:ended, false, past) == :reject)
  end

  laws "navigation hides the result even if the request is repeated" do
    law(departed(previous), expects: Store.retire_review?(true, previous))
    law(later_stop(), expects: Store.retire_review?(false, true))
    law(hangup(), expects: not Store.retire_review?(false, false))
  end

  # Model one row of the materialized ID set. PostgreSQL supplies at most
  # LIMIT locked rows. The live adapter tests exercise the nested-loop plan,
  # concurrent connections and the real expiry and origin comparisons.
  def delete?(private, expired, selected, _would_fit_after_rescan),
    do: private and expired and selected

  laws "only the initial locked deletion batch is eligible" do
    law(old(), expects: delete?(true, true, true, false))
    law(refilled(), expects: not delete?(true, true, false, true))
    law(other_worker(later), expects: not delete?(true, true, false, later))
    law(younger(later), expects: not delete?(true, false, true, later))
    law(ordinary(later), expects: not delete?(false, true, true, later))
  end
end
