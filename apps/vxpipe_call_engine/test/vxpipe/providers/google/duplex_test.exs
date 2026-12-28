defmodule Vxpipe.Providers.Google.DuplexTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.{CapabilityCatalog, Flow.CapabilitySelection}
  alias Vxpipe.Providers.Google.{DuplexSession, STSSession}

  test "Google selects the Duplex transport only for the Duplex model" do
    for id <- ~w(gemini-3.8-live gemini-4-live gemini-live-1 gemini-live-duplex-1) do
      expected = if id == "gemini-live-duplex-1", do: DuplexSession, else: STSSession

      selection = %CapabilitySelection{
        kind: :speech_to_speech,
        provider: "google",
        model: id,
        credential_name: "default",
        options: %{},
        provider_options: %{}
      }

      assert {:ok, ^expected} = CapabilityCatalog.adapter(selection)
    end
  end
end
