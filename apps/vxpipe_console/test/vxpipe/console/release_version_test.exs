defmodule Vxpipe.Console.ReleaseVersionTest do
  use ExUnit.Case, async: true
  import Plug.Conn
  alias Vxpipe.Console.ReleaseVersion

  setup do
    Req.Test.verify_on_exit!()
    :ok
  end

  test "fetches the public stable version without any installation or account data" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "GET"

      assert {conn.scheme, conn.host, conn.request_path, conn.query_string} ==
               {:https, "vxpipe.com", "/latest-version.txt", ""}

      assert get_req_header(conn, "accept") == ["text/plain"]

      for key <- ~w(authorization cookie x-vxpipe-version x-vxpipe-providers if-none-match) do
        assert get_req_header(conn, key) == []
      end

      conn |> put_resp_header("etag", ~s("v1")) |> Req.Test.text("0.8.10\n")
    end)

    assert {:ok, "0.8.10", ~s("v1")} = fetch(nil)

    Req.Test.expect(__MODULE__, fn conn ->
      assert get_req_header(conn, "if-none-match") == [~s("v1")]
      send_resp(conn, 304, "")
    end)

    assert :not_modified = fetch(~s("v1"))
  end

  test "requires a single plain-text stable version and bounds the response" do
    for invalid <- [
          "",
          "v0.8.4",
          "0.8",
          "0.8.4-rc.1",
          "0.8.4+dev",
          "00.8.4",
          " 0.8.4",
          "0.8.4\n0.8.5\n",
          "0.8.4\n\n",
          ~s({"version":"0.8.4"}),
          "0.8." <> String.duplicate("1", 256)
        ] do
      Req.Test.expect(__MODULE__, &Req.Test.text(&1, invalid))
      assert :unavailable = fetch(nil)
    end

    Req.Test.expect(__MODULE__, &Req.Test.html(&1, "0.8.4"))
    assert :unavailable = fetch(nil)
  end

  test "accepts plain text with no newline or a single CRLF" do
    for body <- ["0.8.3", "0.8.3\r\n"] do
      Req.Test.expect(__MODULE__, &Req.Test.text(&1, body))
      assert {:ok, "0.8.3", nil} = fetch(nil)
    end
  end

  test "does not follow redirects, retry errors or echo the upstream response" do
    for status <- [301, 404, 429, 503] do
      Req.Test.expect(__MODULE__, fn conn ->
        conn |> put_resp_header("location", "https://example.test/") |> send_resp(status, "0.8.4")
      end)

      assert :unavailable = fetch(nil)
    end

    Req.Test.expect(__MODULE__, &Req.Test.transport_error(&1, :timeout))
    assert :unavailable = fetch(nil)
  end

  defp fetch(etag), do: ReleaseVersion.fetch(etag, plug: {Req.Test, __MODULE__})
end
