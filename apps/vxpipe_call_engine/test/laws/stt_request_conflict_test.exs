defmodule Vxpipe.CallEngine.STTRequestConflictLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.Usage.SpeechToTextSession

  @moduletag :laws

  # Distinct tokens represent genuine nonempty request IDs. Missing evidence is nil.
  laws "a conflict survives subsequent request evidence" do
    law(sticky(first, next), expects: SpeechToTextSession.request_id_conflict?(true, first, next))
    law(changed(), expects: SpeechToTextSession.request_id_conflict?(false, :a, :b))
    law(same(), expects: not SpeechToTextSession.request_id_conflict?(false, :a, :a))
    law(late(), expects: not SpeechToTextSession.request_id_conflict?(false, nil, :a))
    law(absent(), expects: not SpeechToTextSession.request_id_conflict?(false, :a, nil))
  end
end
