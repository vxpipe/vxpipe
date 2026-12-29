defmodule Vxpipe.CallEngine.DialerLifetimeLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.DialerLifetime
  @moduletag :laws

  # Monitors and the significant child take over after this admission gate.
  laws "a private room needs a live owner and meter before the cutoff" do
    law(valid(), expects: DialerLifetime.admitted?(true, true, true))
    law(expired(), expects: not DialerLifetime.admitted?(true, true, false))
    law(orphan(), expects: not DialerLifetime.admitted?(false, true, true))
    law(unmetered(), expects: not DialerLifetime.admitted?(true, false, true))
  end
end
