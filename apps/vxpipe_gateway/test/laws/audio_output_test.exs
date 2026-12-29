defmodule Vxpipe.Gateway.Media.AudioOutputLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  @moduletag :laws

  alias Vxpipe.Gateway.Media.{AudioOutput, EgressAcceptance, RoomAudioEgress}

  # The egress executes the actions sequentially. The monitored integration
  # test checks actual delivery order with a synchronous telemetry observer.
  laws "a terminal output failure notifies the owner before synchronous reporting" do
    law(release(),
      expects:
        RoomAudioEgress.failure_actions(:release, :output_release_uncertain) == [
          {:notify,
           {:vxpipe_connection_unavailable, {:room_audio_output, :output_release_uncertain}}},
          {:report, :release, :output_release_uncertain}
        ]
    )

    law(pipeline(),
      expects:
        RoomAudioEgress.failure_actions(:pipeline, :transport_closed) == [
          {:notify, {:vxpipe_connection_unavailable, {:room_audio_output, :transport_closed}}},
          {:report, :pipeline, :transport_closed}
        ]
    )
  end

  # A paced phone frame lasts 20 ms. Times are monotonic milliseconds on
  # the room clock. Runtime tests cover the timer and acknowledgment order.
  laws "only a continuous turn inherits the previous frame's deadline" do
    law(first(), expects: AudioOutput.playback_window(nil, -900) == {-900, -900, -880})
    law(on_time(), expects: AudioOutput.playback_window({100, 100, 120}, 120) == {120, 120, 140})
    law(late(), expects: AudioOutput.playback_window({100, 100, 120}, 139) == {120, 139, 140})
    law(stalled(), expects: AudioOutput.playback_window({100, 100, 120}, 140) == {140, 140, 160})
    law(resumed(), expects: AudioOutput.playback_window({100, 100, 120}, 500) == {500, 500, 520})
    law(new_turn(), expects: AudioOutput.playback_window(nil, 127) == {127, 127, 147})
  end

  # Use an atom for an opaque run reference. Production handoffs are covered
  # by gateway tests which exercise the real packet and confirmation counters.
  laws "a mid-turn listener keeps the shared position on either transport" do
    law(phone(),
      expects:
        EgressAcceptance.source_frame(%{source_frame: {:run, 25}, played_frames: 0}) == {:run, 25}
    )

    law(web(),
      expects:
        EgressAcceptance.source_frame(%{source_frame: {:run, 24}, played_packets: 1}) ==
          {:run, 25}
    )

    law(untagged(), expects: EgressAcceptance.source_frame(%{played_packets: 1}) == nil)
  end
end
