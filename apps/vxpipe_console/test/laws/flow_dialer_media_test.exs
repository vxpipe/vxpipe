defmodule Vxpipe.Console.FlowDialerMediaLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Browser model. Matching includes the expected channel, request ID, label,
  # type and supported major version. Vitest checks the actual frames and timer.
  def handshake(server_ready, matching) do
    cond do
      matching -> :ok
      server_ready -> :deadline
      true -> :waiting
    end
  end

  laws "only a matching response satisfies readiness after Entry" do
    law(early(), expects: handshake(false, true) == :ok)
    law(entry(), expects: handshake(false, false) == :waiting)
    law(missing(), expects: handshake(true, false) == :deadline)
    law(complete(), expects: handshake(true, true) == :ok)
  end

  def media(cancelled, device, connected, _blocked, _muted) do
    cond do
      cancelled or not device -> :release
      connected -> :usable
      true -> :wait
    end
  end

  laws "audio playback does not control attachment or retain a cancelled microphone" do
    law(blocked(mute), expects: media(false, true, true, true, mute) == :usable)
    law(muted(sound), expects: media(false, true, true, sound, true) == :usable)
    law(waiting(sound, mute), expects: media(false, true, false, sound, mute) == :wait)

    law(late(device, peer, sound, mute),
      expects: media(true, device, peer, sound, mute) == :release
    )

    law(lost(peer, sound, mute), expects: media(false, false, peer, sound, mute) == :release)
  end
end
