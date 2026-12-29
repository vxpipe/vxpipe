defmodule Vxpipe.Calls.DialerUsageLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Calls.Dialer.Usage
  @moduletag :laws
  laws "measured failed and interrupted work counts, missing units stay unknown" do
    law(completed(), expects: Usage.known?(:succeeded, true))
    law(failed(), expects: Usage.known?(:failed, true))
    law(cancelled(), expects: Usage.known?(:cancelled, true))
    law(unknown(), expects: not Usage.known?(:unknown, true))
    law(missing(), expects: not Usage.known?(:failed, false))
    law(open(), expects: not Usage.known?(:in_progress, true))
  end
end
