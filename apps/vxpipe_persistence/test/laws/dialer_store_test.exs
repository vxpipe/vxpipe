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
end
