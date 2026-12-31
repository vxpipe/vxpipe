defmodule Vxpipe.Calls.AgentTranscriptGapLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Calls.CallFact

  @moduletag :laws

  laws "a gap has no public event sequence" do
    law(private(), expects: CallFact.valid_public_sequence?(:agent_transcript_unavailable, nil))
    law(denied(), expects: not CallFact.valid_public_sequence?(:agent_transcript_unavailable, 1))
    law(spoken(), expects: CallFact.valid_public_sequence?(:participant_transcription_final, 1))

    law(invalid(),
      expects: not CallFact.valid_public_sequence?(:participant_transcription_final, 0)
    )
  end
end
