defmodule Vxpipe.Calls.ProviderVisibilityTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Calls.ProviderVisibility

  @moduletag :laws

  # Identity supplies the provider opt-in separately from the benchmark flag.
  # HTTP and MCP checks cover persistence, authorization and catalog projection.
  laws "the MorseCode opt-in controls both diagnostic providers together" do
    law(disabled(),
      expects: ProviderVisibility.hidden_ids(false) == ["morse_code", "morse_code_api"]
    )

    law(enabled(), expects: ProviderVisibility.hidden_ids(true) == [])
  end
end
