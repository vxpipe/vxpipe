defmodule Vxpipe.Gateway.Telephony.SIP.ListenerTest do
  use ExUnit.Case, async: false

  @variable "SIP_LISTENER_CALL_LIMIT"

  setup do
    previous = System.get_env(@variable)
    on_exit(fn -> System.put_env(%{@variable => previous}) end)
  end

  test "an empty setting keeps Sipper's default and a configured limit is per listener" do
    for {value, expected} <- [{nil, nil}, {"", nil}, {"1", 1}, {"1000", 1000}, {"1024", 1024}] do
      assert configured_limit(value) == expected
    end
  end

  test "invalid bounds and partially parsed values prevent startup" do
    for value <- ["0", "-1", "1025", "1.5", "1000calls"] do
      assert_raise RuntimeError, ~r/SIP_LISTENER_CALL_LIMIT.*1 to 1024/, fn ->
        configured_limit(value)
      end
    end
  end

  defp configured_limit(value) do
    System.put_env(%{@variable => value})

    Path.expand("../../../../../../../config/runtime.exs", __DIR__)
    |> Config.Reader.read!(env: :test, target: :host)
    |> Keyword.fetch!(:vxpipe_gateway)
    |> Keyword.get(:sip_entry_limit)
  end
end
