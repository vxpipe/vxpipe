defmodule Vxpipe.CallEngine.Speech.ShutdownLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.Session

  @moduletag :laws

  # Distinct atoms model the generation's tree PID and its original supervisor
  # PID. Runtime tests hold each shutdown open and verify the deadline.
  laws "losing the controller still requires a process to confirm shutdown" do
    law(registered(), expects: Session.controller_exit_target(:tree, :sessions) == :tree)
    law(missing(), expects: Session.controller_exit_target(nil, :sessions) == :sessions)
  end
end
