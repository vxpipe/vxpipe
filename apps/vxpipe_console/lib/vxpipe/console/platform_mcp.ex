defmodule Vxpipe.Console.PlatformMcp do
  @moduledoc "Resolves the installation's Platform MCP URL for Console setup instructions."

  alias Vxpipe.Gateway.OAuth.Configuration

  def endpoint do
    options = Configuration.build(Application.get_env(:vxpipe_console, :oauth, []))

    case Configuration.resolve(options) do
      {:ok, %{enabled: true, resource: resource}} -> resource
      _ -> nil
    end
  rescue
    # Invalid setup URLs must not prevent users from revoking existing grants.
    ArgumentError -> nil
  end
end
