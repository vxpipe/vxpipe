defmodule Vxpipe.Persistence.AudioQualityStoreLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Persistence.AudioQualityStore
  @moduletag :laws

  # Room ownership and a verified incarnation are checked before this state gate.
  laws "a failure can race with the room's last report" do
    law(failed(), expects: AudioQualityStore.accepts_state?(:failed))
    law(prepared(), expects: not AudioQualityStore.accepts_state?(:prepared))
  end
end
