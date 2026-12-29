defmodule Vxpipe.Calls.DialerInspectionLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Calls.Dialer.Inspection
  @moduletag :laws

  # Equal numbers stand for equal server-issued identities. Tenant and call
  # equality are checked again by the shared inspector for every record.
  laws "a private result cannot use another room or its replacement" do
    law(exact(), expects: Inspection.exact_room?(1, 2, 1, 2))
    law(replaced(), expects: not Inspection.exact_room?(1, 2, 1, 3))
    law(other(), expects: not Inspection.exact_room?(1, 2, 3, 2))
    law(crossed(), expects: not Inspection.exact_room?(1, 2, 2, 1))
  end
end
