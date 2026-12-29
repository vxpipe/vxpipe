defmodule Vxpipe.Gateway.ReleaseVersionLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Snapshot the default MCP mount and the built OTP application. The endpoint
  # test covers the actual handshake, including JSON serialization.
  @installed to_string(Application.spec(:vxpipe_gateway, :vsn))
  @advertised Vxpipe.Gateway.MCP.Handler.init(handler_timeout: 150, call_creation_timeout: 800).info.version

  laws "release metadata" do
    law(mcp_reports_installed_version(), expects: @advertised == @installed)
  end

  # A published GitHub release with matching package versions and a tested image.
  # The shell tests cover tag syntax, ancestry, SDK pins and the registry commands.
  def publish?(on_main, tagged_pre, github_pre), do: on_main and tagged_pre == github_pre

  def promote?(on_main, tagged_pre, github_pre, latest) do
    publish?(on_main, tagged_pre, github_pre) and not tagged_pre and latest
  end

  laws "only the latest stable image can move the floating tag" do
    law(candidate(), expects: publish?(true, true, true))
    law(isolated(), expects: not promote?(true, true, true, true))
    law(mislabeled(), expects: not publish?(true, true, false))
    law(wrong_tag(), expects: not publish?(true, false, true))
    law(unmerged(pre), expects: not publish?(false, pre, pre))
    law(rollback(), expects: not promote?(true, false, false, false))
    law(stable(), expects: promote?(true, false, false, true))
  end
end
