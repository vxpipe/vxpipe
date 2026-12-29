defmodule Vxpipe.Gateway.TestRTVIReadiness do
  @moduledoc false

  import ExUnit.Assertions

  def assert_ready(client, channel, track, id) do
    await_ready(client, channel, track, id, System.monotonic_time(:millisecond) + 5_000)
  end

  defp await_ready(client, channel, track, id, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    assert remaining > 0, "timed out waiting for bot-ready"

    receive do
      # Startup audio may be queued alongside transfer progress. Only audio
      # following bot-ready can count as a reply to the subsequent request.
      {:ex_webrtc, ^client, {:rtp, ^track, _rid, _packet}} ->
        await_ready(client, channel, track, id, deadline)

      {:ex_webrtc, ^client, {:data, ^channel, payload}} ->
        case JSON.decode!(payload) do
          %{"label" => "rtvi-ai", "id" => ^id, "type" => "bot-ready"} ->
            :ok

          %{
            "label" => "rtvi-ai",
            "type" => "server-message",
            "data" => %{"t" => "vxpipe.transfer", "v" => 1}
          } ->
            await_ready(client, channel, track, id, deadline)

          _unexpected ->
            flunk("unexpected RTVI response before bot-ready")
        end
    after
      remaining -> flunk("timed out waiting for bot-ready")
    end
  end
end
