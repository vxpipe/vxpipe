defmodule Vxpipe.CallEngine.Speech.SocketAuthenticationTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Speech.SocketConnection
  alias Vxpipe.CallEngine.TestSpeechWireServer

  test "a plain HTTP request does not count as a speech handshake" do
    conn =
      Plug.Test.conn(:get, "/speech")
      |> Plug.Conn.put_req_header("connection", "close")
      |> TestSpeechWireServer.call(owner: self(), response: :reject)

    refute_received {:speech_wire_authorization, _}
    refute_received {:speech_wire_model, _}
    assert conn.status == 404
  end

  test "an upgrade check authenticates without sending a configuration or audio" do
    for {response, expected} <- [
          {:upgrade, :ok},
          {:reject, {:error, :provider_credential_rejected}},
          {:stall, {:error, :provider_validation_unavailable}}
        ] do
      server = start_supervised!({TestSpeechWireServer, owner: self(), response: response})

      connection = %{
        url: TestSpeechWireServer.endpoint(server),
        headers: [{"authorization", "Bearer sample"}]
      }

      assert SocketConnection.check_credentials(connection, 500) == expected
      assert_receive {:speech_wire_authorization, ["Bearer sample"]}
      refute_received {:speech_wire_frame, _, :text, _}

      if response == :stall do
        assert_receive {:speech_wire_stalled, worker}
        send(worker, :release)
      end
    end
  end
end
