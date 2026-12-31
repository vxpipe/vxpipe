defmodule Vxpipe.CallEngine.NativeHangupTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  @moduletag :laws
  alias Vxpipe.CallEngine.RoomAuthority.EndCall
  alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.HangupSource

  # Native output retires after provider generation and local playback or a fence.
  # The room checks identity and authorization separately.
  laws "only unfinished speech delays an authorized native hangup" do
    law(retired(sequence), expects: not EndCall.protected_turn?(nil, sequence))

    law(active(),
      expects: EndCall.protected_turn?(%{source_sequence: 1}, 1)
    )

    law(active_later(), expects: EndCall.protected_turn?(%{source_sequence: 2}, 2))
    law(reused(), expects: not EndCall.protected_turn?(%{source_sequence: 2}, 1))
  end

  # Distinct constants model the process, input epoch and command identities.
  # The room owns the original dispatch and the latest attachment. The
  # result may arrive before or after local playback finishes.
  laws "a delayed tool cannot acquire another input's authority" do
    law(same(),
      expects: HangupSource.current_input?({:speech, 1, :first}, :speech, 1, :first)
    )

    law(replaced(),
      expects: not HangupSource.current_input?({:old, 1, :first}, :new, 1, :first)
    )

    law(resumed(),
      expects: not HangupSource.current_input?({:speech, 1, :first}, :speech, 2, :first)
    )

    law(superseded(),
      expects: not HangupSource.current_input?({:speech, 1, 1}, :speech, 1, 2)
    )
  end
end
