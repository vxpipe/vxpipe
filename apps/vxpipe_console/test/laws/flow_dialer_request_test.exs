defmodule Vxpipe.Console.FlowDialerRequestLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Console.FlowDialerRequest
  @moduletag :laws

  # Request fields are decoded to a string-keyed map. Required keys are
  # distinct. HTTP tests cover the editor session and exact field names.
  laws "a control message cannot substitute or append a caller binding" do
    law(valid(), expects: FlowDialerRequest.exact?(6, 6, true))
    law(added(), expects: not FlowDialerRequest.exact?(6, 7, true))
    law(swapped(), expects: not FlowDialerRequest.exact?(6, 6, false))
    law(missing(), expects: not FlowDialerRequest.exact?(6, 5, false))
  end
end
