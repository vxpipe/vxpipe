defmodule Vxpipe.Persistence.DialerStoreLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Persistence.Dialer.Store
  @moduletag :laws

  # Ownership, session, editor and flow matches are exercised against PostgreSQL.
  laws "only a live active connection may replace a previous result" do
    law(connected(), expects: Store.replaceable?(:active, true))
    law(starting(), expects: not Store.replaceable?(:starting, true))
    law(lapsed(), expects: not Store.replaceable?(:active, false))
    law(ended(), expects: not Store.replaceable?(:ended, false))
  end

  laws "navigation hides the result even if the request is repeated" do
    law(departed(previous), expects: Store.retire_review?(true, previous))
    law(later_stop(), expects: Store.retire_review?(false, true))
    law(hangup(), expects: not Store.retire_review?(false, false))
  end
end
