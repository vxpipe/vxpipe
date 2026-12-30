defmodule Vxpipe.CallEngine.DataRequest.WindowLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.DataRequest.Window
  @moduletag :laws

  # The writer checks attempt identity, ownership and the waiting flag first.
  # The second input is true only strictly before the monotonic deadline.
  laws "a delayed transport failure cannot bypass the retry boundary" do
    law(no_replay(reason), expects: Window.open?(:timeout, reason) == false)
    law(silent(), expects: Window.open?(:withdrawn, :timeout) == true)
    law(worker(), expects: Window.open?(:withdrawn, :delivery_failed) == false)
    law(early(), expects: Window.result(:timeout, true) == :early)
    law(failed(), expects: Window.result(:delivery_failed, true) == :delivery_failed)
    law(due(), expects: Window.result(:timeout, false) == :timeout)
    law(late(), expects: Window.result(:delivery_failed, false) == :timeout)
  end

  # Durations use microseconds. The room still owns an ordinary immediate timeout.
  laws "only the remaining private lifetime can be promised to the receiver" do
    law(ordinary(requested),
      expects: Window.response_window(requested, nil) === requested,
      proof: ~LEAN"""
      simp [«ordinary:ensures/1», Elixir.Vxpipe.CallEngine.DataRequest.Window.«response_window/2», Erlang.erlang.«=:=/2»]
      """
    )

    law(immediate(), expects: Window.response_window(0, nil) == 0)
    law(shorter(), expects: Window.response_window(120_000_000, 6_000_001) == 6_000_001)
    law(longer(), expects: Window.response_window(120_000_000, 180_000_000) == 120_000_000)
    law(exact(), expects: Window.response_window(120_000_000, 0) == :expired)
    law(past(), expects: Window.response_window(120_000_000, -1) == :expired)
  end
end
