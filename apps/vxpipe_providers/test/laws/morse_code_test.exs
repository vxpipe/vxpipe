defmodule Vxpipe.Providers.MorseCodeLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.MorseCode
  @moduletag :laws

  # The registry test pins the profile chosen by each installed ID.
  laws "only the remote Morse profile can own credentials and only local can handle two-way speech" do
    law(built_in(), expects: not Map.has_key?(MorseCode.capabilities(:morsecode), :credential))
    law(hosted(), expects: Map.has_key?(MorseCode.capabilities(:morsecode_api), :credential))
    law(local_agent(), expects: Map.has_key?(MorseCode.capabilities(:morsecode), :sts))
    law(remote_agent(), expects: not Map.has_key?(MorseCode.capabilities(:morsecode_api), :sts))
  end
end
