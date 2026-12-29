defmodule Vxpipe.Providers.Profiled do
  @moduledoc """
  A provider that owns multiple exact registrations. Each profile is selected by
  the registry and declares its own capabilities. There is no default profile.
  """
  @callback capabilities(profile :: atom()) :: %{
              optional(Vxpipe.Providers.capability()) => module()
            }
end
