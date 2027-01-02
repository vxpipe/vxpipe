defmodule Vxpipe.Gateway.Telephony.SIP.ListenerTest do
  use ExUnit.Case, async: false

  @variable "SIP_LISTENER_CALL_LIMIT"

  @pending "SIP_PENDING_CALL_LIMIT"

  setup do
    previous = Map.new([@variable, @pending], &{&1, System.get_env(&1)})
    on_exit(fn -> System.put_env(previous) end)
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

  test "pending limits are independent of retained entry limits" do
    for {value, expected} <- [
          {nil, nil},
          {"", nil},
          {"  ", nil},
          {"1", 1},
          {"32", 32},
          {"128", 128}
        ] do
      config = configured_limits("1000", value)
      assert Keyword.fetch!(config, :sip_entry_limit) == 1000
      assert Keyword.get(config, :sip_pending_limit) == expected
    end

    config = configured_limits(nil, "64")
    refute Keyword.has_key?(config, :sip_entry_limit)
    assert Keyword.fetch!(config, :sip_pending_limit) == 64
  end

  test "invalid pending limits prevent startup" do
    for value <- ["0", "-1", "129", "1.5", "32calls"] do
      assert_raise RuntimeError, ~r/SIP_PENDING_CALL_LIMIT.*1 to 128/, fn ->
        configured_limits(nil, value)
      end
    end
  end

  defp configured_limit(value), do: Keyword.get(configured_limits(value, nil), :sip_entry_limit)

  defp configured_limits(value, pending) do
    System.put_env(%{@variable => value, @pending => pending})

    Path.expand("../../../../../../../config/runtime.exs", __DIR__)
    |> Config.Reader.read!(env: :test, target: :host)
    |> Keyword.fetch!(:vxpipe_gateway)
  end
end
