defmodule Vxpipe.Providers.Profiled do
  @moduledoc """
  A provider that owns multiple exact registrations. Each profile is selected by
  the registry and declares its own capabilities. There is no default profile.
  """
  @callback capabilities(profile :: atom()) :: %{
              optional(Vxpipe.Providers.capability()) => module()
            }

  @callback speech_telemetry(profile :: atom()) :: Vxpipe.Providers.SpeechLabels.settings()
  @optional_callbacks speech_telemetry: 1
end
