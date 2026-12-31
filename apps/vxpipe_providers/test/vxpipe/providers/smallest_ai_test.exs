defmodule Vxpipe.Providers.SmallestAITest do
  use ExUnit.Case, async: true
  alias Vxpipe.Providers.Registry

  test "a Smallest.ai key can only be checked against the fixed Hydra upgrade endpoint" do
    assert {:ok, validator} = Registry.resolve_capability("smallest_ai", :credential_validation)
    assert {:ok, request} = validator.request("api_key", %{"api_key" => "example"})
    assert request[:url] == "wss://api.smallest.ai/waves/v1/s2s?model=hydra-v1.1"
    assert request[:headers] == [{"authorization", "Bearer example"}]

    for payload <- [
          %{},
          %{"api_key" => "with spaces"},
          %{"api_key" => "example", "url" => "wss://example.test"}
        ] do
      assert {:error, :invalid_provider_auth} = validator.request("api_key", payload)
    end
  end
end
