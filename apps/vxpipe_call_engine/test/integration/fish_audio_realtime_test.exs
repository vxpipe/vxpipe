defmodule Vxpipe.CallEngine.Integration.FishAudioRealtimeTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine.LiveRealtime
  alias Vxpipe.Providers.FishAudio.{Realtime, RealtimeSession}

  @moduletag :live_providers
  @moduletag :live_fish_audio
  @moduletag :capture_log
  @moduletag timeout: 45_000

  test "Realtime1-Mini handles paced speech, transcripts and credited output" do
    LiveRealtime.check_model(
      :fish_audio,
      Realtime,
      RealtimeSession,
      "FISHAUDIO_API_KEY",
      Vxpipe.Providers.LiveModels.speech("fish_audio", :sts),
      1
    )
  end
end
