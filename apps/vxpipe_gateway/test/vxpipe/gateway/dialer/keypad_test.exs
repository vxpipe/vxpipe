defmodule Vxpipe.Gateway.Dialer.KeypadTest do
  use ExUnit.Case, async: true
  alias Vxpipe.Gateway.Dialer.Keypad

  defp command(n, key \\ "1") do
    %{
      run_id: "run",
      command_id: "#{n}.c2632843-988a-48be-9c2c-27c5fffa97fc",
      sequence: n,
      activation_id: "menu",
      key: key
    }
  end

  defp send_to_room(result) do
    fn event, key, menu ->
      send(self(), {:pressed, event, key, menu})
      result
    end
  end

  test "an intentional repeat gets its own event, a lost reply and closed run cannot replay it" do
    original = command(1)
    ledger = Keypad.new("run")
    call = send_to_room({:ok, :applied})
    assert {{:ok, %{status: :applied} = result}, first} = Keypad.press(ledger, original, call)
    assert_received {:pressed, id, "1", "menu"}
    refute id == original.command_id
    assert {{:ok, ^result}, ^first} = Keypad.press(first, original, nil)
    assert {{:ok, ^result}, ^first} = Keypad.press(first, original, call)

    assert {{:error, :conflicting_key}, ^first} =
             Keypad.press(first, %{original | key: "9"}, call)

    assert {{:error, :conflicting_key}, ^first} =
             Keypad.press(first, %{original | activation_id: "new"}, call)

    refute_received {:pressed, _, _, _}
    assert {{:ok, _}, next} = Keypad.press(first, command(3), call)
    assert_received {:pressed, other, "1", "menu"}
    refute other == id
    assert {{:error, :old_sequence}, ^next} = Keypad.press(next, command(2), call)
    refute_received {:pressed, _, _, _}
  end

  test "an interrupted press stays rejected after media recovers" do
    cmd = command(1, "6")
    assert {{:error, :not_connected}, ledger} = Keypad.press(Keypad.new("run"), cmd, nil)
    deliver = send_to_room({:ok, :started})
    assert {{:error, :not_connected}, ^ledger} = Keypad.press(ledger, cmd, deliver)
    assert {:error, :not_connected} = Keypad.status(ledger, cmd.command_id)

    assert {{:error, :conflicting_key}, ^ledger} =
             Keypad.press(ledger, %{cmd | key: "9"}, deliver)

    refute_received {:pressed, _, _, _}
  end

  test "rejects other runs, malformed input, caller-supplied identity and stale sequence reuse" do
    ledger = Keypad.new("run")

    for override <- [
          %{run_id: "stale"},
          %{key: "x"},
          %{sequence: 0},
          %{sequence: 2},
          %{activation_id: ""},
          %{key: "00"},
          %{event_id: "another"},
          %{source: :media_stream},
          %{command_id: "invalid"}
        ] do
      cmd = Map.merge(command(1), override)

      assert {{:error, :invalid_keypad_input}, ^ledger} =
               Keypad.press(ledger, cmd, send_to_room({:ok, :applied}))
    end

    refute_received {:pressed, _, _, _}
  end

  test "actual transfer completion, failure and indeterminate replies correlate only on the server event" do
    for {{initial, outcome}, final} <- [
          {{{:ok, :started}, :pending}, :applied},
          {{{:ok, :started}, :pending}, :failed},
          {{{:error, :room_unavailable}, :unconfirmed}, :ignored}
        ] do
      cmd = command(2, "6")

      assert {{:ok, %{status: ^outcome}}, ledger} =
               Keypad.press(Keypad.new("run"), cmd, send_to_room(initial))

      assert_received {:pressed, event, "6", "menu"}
      assert ^ledger = Keypad.reconcile(ledger, [fact(cmd.command_id, :applied), %{kind: :other}])
      done = Keypad.reconcile(ledger, [fact(event, final)])
      assert {:ok, %{status: ^final} = result} = Keypad.status(done, cmd.command_id)
      assert {{:ok, ^result}, ^done} = Keypad.press(done, cmd, nil)
      assert ^done = Keypad.reconcile(done, [fact(event, :failed)])
      refute_received {:pressed, _, _, _}
    end
  end

  test "a missing transfer outcome becomes unconfirmed once the last evidence is sealed" do
    cmd = command(1, "6")

    {{:ok, %{status: :pending}}, open} =
      Keypad.press(Keypad.new("run"), cmd, send_to_room({:ok, :started}))

    assert_received {:pressed, event, "6", "menu"}
    {{:ok, applied}, ledger} = Keypad.press(open, command(2), send_to_room({:ok, :applied}))
    closed = Keypad.seal(ledger)
    assert {:ok, %{status: :unconfirmed}} = Keypad.status(closed, cmd.command_id)
    assert {{:ok, %{status: :unconfirmed}}, ^closed} = Keypad.press(closed, cmd, nil)
    assert {:ok, ^applied} = Keypad.status(closed, command(2).command_id)
    assert ^closed = Keypad.reconcile(closed, [fact(event, :applied)])
  end

  test "the bounded history never reopens an evicted sequence" do
    call = fn _, _, _ -> {:ok, {:ignored, :stale_activation}} end

    ledger =
      Enum.reduce(1..300, Keypad.new("run"), fn n, ledger ->
        assert {{:ok, %{status: :ignored, reason: "stale_activation"}}, next} =
                 Keypad.press(ledger, command(n, "#"), call)

        next
      end)

    assert {:error, :unknown_key} = Keypad.status(ledger, command(1).command_id)
    assert {{:error, :old_sequence}, ^ledger} = Keypad.press(ledger, command(1), nil)

    assert {{:error, :invalid_keypad_input}, ^ledger} =
             Keypad.press(ledger, %{command(1) | sequence: 301}, call)
  end

  defp fact(id, status),
    do: %{kind: :keypad_pressed, payload: %{"event_id" => id, "outcome" => to_string(status)}}
end
