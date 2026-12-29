defmodule Vxpipe.Providers.Profiled do
  @moduledoc """
  A provider that owns multiple exact registrations. Each profile is selected by
  the registry and declares its own capabilities. There is no default profile.
  """
  @callback capabilities(profile :: atom()) :: %{
              optional(Vxpipe.Providers.capability()) => module()
            }

  @callback speech_telemetry(profile :: atom()) :: Vxpipe.Providers.SpeechLabels.settings()
  @callback language_catalog(profile :: atom()) :: module() | nil
  @optional_callbacks speech_telemetry: 1, language_catalog: 1
end
