defmodule Vxpipe.CallEngine.Speech.InputLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.Input

  @moduletag :laws

  # Allocation validity is sampled by the worker before delivery. The runtime
  # tests exercise revocation, exact dispatch references and provider results.
  laws "an admitted input still needs live authority and time remaining" do
    law(live(), expects: Input.deliverable?(true, 20, 19))
    law(expired(), expects: not Input.deliverable?(true, 20, 20))
    law(late(), expects: not Input.deliverable?(true, 20, 21))
    law(revoked(), expects: not Input.deliverable?(false, 20, 19))
  end
end
