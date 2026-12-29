defmodule Vxpipe.Gateway.DialerObserverLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.Dialer.Observer
  @moduletag :laws

  # Cursor assignment and registration are serialized by the run owner.
  # The first read has no cursor. Discard must take priority over a match.
  laws "only a current subscriber to a retained result may wait" do
    law(initial(), expects: Observer.subscription(false, 0, nil) == :current)
    law(match(), expects: Observer.subscription(false, 1, 1) == :wait)
    law(gap(), expects: Observer.subscription(false, 2, 1) == :current)
    law(replaced(), expects: Observer.subscription(true, 1, 1) == :closed)
    law(released(), expects: Observer.subscription(true, 1, nil) == :closed)
  end

  laws "a delayed summary cannot cross a newer read or a terminal transition" do
    law(stable(), expects: Observer.current?({7, :active}, 7, :active))
    law(advanced(), expects: not Observer.current?({7, :active}, 8, :active))
    law(sealed(), expects: not Observer.current?({7, :active}, 7, :ended))
  end
end
