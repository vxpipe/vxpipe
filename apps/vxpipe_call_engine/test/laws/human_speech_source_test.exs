defmodule Vxpipe.CallEngine.HumanSpeechSourceTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.ConnectionSpeechPreparation
  @moduletag :laws

  # The room serializes admission. The room tests cover selection, transfers
  # and the interval between admission and binding.
  laws "only a second source for the same remote recognizer conflicts" do
    law(duplicate(), expects: ConnectionSpeechPreparation.conflicts?(true, true))
    law(distinct(), expects: not ConnectionSpeechPreparation.conflicts?(false, true))
    law(local(), expects: not ConnectionSpeechPreparation.conflicts?(true, false))
    law(unconfigured(), expects: not ConnectionSpeechPreparation.conflicts?(false, false))
  end
end
