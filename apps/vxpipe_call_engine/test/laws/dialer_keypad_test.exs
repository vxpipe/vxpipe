defmodule Vxpipe.CallEngine.DialerKeypadLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.RoomAuthority.Keypad
  @moduletag :laws
  # The room has checked the exact caller attachment. Activation identities
  # represent distinct visits to the menu, even if the same key is mapped.
  laws "a delayed browser key cannot cross menus" do
    law(stale(), expects: Keypad.stale?(:webrtc, true, :a, :b))
    law(current(), expects: not Keypad.stale?(:webrtc, true, :a, :a))
    law(inactive(), expects: not Keypad.stale?(:webrtc, false, :a, :none))
    law(phone(), expects: not Keypad.stale?(:media_stream, true, nil, :b))
  end

  laws "the Entry menu cannot accept input before the wait begins" do
    law(wait(), expects: Keypad.entry_phase(false, false, false) == :waiting)
    law(play(), expects: Keypad.entry_phase(false, false, true) == :opening)
    law(open(), expects: Keypad.entry_phase(true, false, false) == :active)
    law(transfer(), expects: Keypad.entry_phase(false, true, false) == :active)
  end
end
