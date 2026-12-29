defmodule Vxpipe.Calls.EditorCreationLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Calls.EditorCreation
  @moduletag :laws

  # A browser editor already passed the tenant write check. SQL verifies the
  # receipt key and input, and keeps the initial revision atomic.
  laws "a creation retry cannot stand in for an edit of an existing flow" do
    law(new_request(), expects: EditorCreation.eligible?(true, false))
    law(append(), expects: not EditorCreation.eligible?(true, true))
    law(malformed(), expects: not EditorCreation.eligible?(false, false))
  end
end
