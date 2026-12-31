defmodule Vxpipe.CallEngine.Capability.SpeechToSpeech.ClipDispositionLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.Clips
  @moduletag :laws

  # Capture is opened only for an authorized listener. The clip still
  # needs the original sink's receipt and fresh permission to submit.
  laws "only requested positive playback outside a hold can request a job" do
    law(completed(), expects: Clips.disposition(true, {:ok, :turn, 20}, :completed) == :played)

    law(interrupted(),
      expects: Clips.disposition(true, {:ok, :turn, 1}, :request_interrupt) == :played
    )

    law(held(), expects: Clips.disposition(true, {:ok, :turn, 20}, :hold) == :revoked)
    law(silent(), expects: Clips.disposition(true, {:ok, :turn, 0}, :hold) == :silent)
    law(unknown(), expects: Clips.disposition(true, :unknown, :completed) == :unknown_playback)
    law(unrequested(), expects: Clips.disposition(false, :unknown, :hold) == :not_requested)
  end
end
