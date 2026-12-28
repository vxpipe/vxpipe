defmodule Vxpipe.CallEngine.Integration.ElevenLabsRealtimeTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine.LiveRealtime
  alias Vxpipe.Providers.ElevenLabs.{Realtime, RealtimeSession}

  @moduletag :live_providers
  @moduletag :live_elevenlabs
  @moduletag :capture_log
  @moduletag timeout: 45_000

  test "Mini handles recorded speech with native turn detection and credited output" do
    LiveRealtime.check_model(
      :elevenlabs,
      Realtime,
      RealtimeSession,
      "ELEVENLABS_API_KEY",
      "eleven_realtime_v1_mini",
      2
    )
  end

  test "Max handles recorded speech with native turn detection and credited output" do
    LiveRealtime.check_model(
      :elevenlabs,
      Realtime,
      RealtimeSession,
      "ELEVENLABS_API_KEY",
      "eleven_realtime_v1_max",
      1
    )
  end
end
