defmodule Vxpipe.Gateway.DialerKeypadLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Gateway.Dialer.Keypad
  @moduletag :laws
  # The owner serializes valid commands and retains the greatest sequence
  # even when older command receipts have been evicted.
  laws "a press without a receipt can only advance the sequence" do
    law(duplicate(), expects: not Keypad.fresh?(34, 34))
    law(old(), expects: not Keypad.fresh?(1, 257))
    law(gap(), expects: Keypad.fresh?(3, 1))
    law(first(), expects: Keypad.fresh?(1, 0))
  end
end
