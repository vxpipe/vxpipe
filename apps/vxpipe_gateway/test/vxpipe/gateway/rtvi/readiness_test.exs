defmodule Vxpipe.Gateway.TestRTVIReadinessTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Gateway.TestRTVIReadiness

  test "only media after the matching ready reply counts toward the live speech assertions" do
    data(%{"type" => "server-message", "data" => %{"t" => "vxpipe.transfer", "v" => 1}})
    send(self(), {:ex_webrtc, self(), {:rtp, :track, nil, :setup}})
    data(%{"type" => "bot-ready", "id" => "request"})
    send(self(), {:ex_webrtc, self(), {:rtp, :track, nil, :reply}})

    assert :ok = TestRTVIReadiness.assert_ready(self(), :chat, :track, "request")
    refute_received {:ex_webrtc, _, {:rtp, :track, nil, :setup}}
    assert_received {:ex_webrtc, _, {:rtp, :track, nil, :reply}}
  end

  test "an error or a different request cannot satisfy readiness" do
    for type <- ["error", "bot-ready"] do
      data(%{"type" => type, "id" => "unrelated"})

      assert_raise ExUnit.AssertionError, ~r/unexpected RTVI response/, fn ->
        TestRTVIReadiness.assert_ready(self(), :chat, :track, "request")
      end
    end
  end

  defp data(message) do
    payload = JSON.encode!(Map.put(message, "label", "rtvi-ai"))
    send(self(), {:ex_webrtc, self(), {:data, :chat, payload}})
  end
end
