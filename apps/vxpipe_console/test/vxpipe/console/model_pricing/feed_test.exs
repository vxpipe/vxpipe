defmodule Vxpipe.Console.ModelPricing.FeedTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  alias Vxpipe.Console.ModelPricing.Feed

  @empty %{"schema_version" => 1, "currency" => "USD", "providers" => %{}}

  setup do
    Req.Test.verify_on_exit!()
    :ok
  end

  test "fetches the entire speech directory with no tenant or installation details" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert_public(conn)

      assert {conn.host, conn.request_path, conn.query_string} ==
               {"directory.vxpipe.com", "/v1/pricing.json", ""}

      assert get_req_header(conn, "if-none-match") == []
      conn |> put_resp_header("etag", ~s("speech")) |> Req.Test.json(@empty)
    end)

    assert fetch(:directory) == {:ok, %{}, ~s("speech")}
  end

  test "requests chat and Decisions from v2 together, accepting a catalog larger than a directory page" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert_public(conn)
      assert {conn.host, conn.request_path} == {"models.dev", "/experimental/v2.0/api.json"}
      assert URI.decode_query(conn.query_string) == %{"type" => "chat,decision"}
      assert get_req_header(conn, "if-none-match") == [~s("old")]

      model = %{
        id: "jev-latest",
        type: "decision",
        api: %{systemone: %{}},
        cost: %{text: %{input: %{price: 0.042}, output: %{price: 0}}}
      }

      Req.Test.json(conn, %{
        typesafe: %{id: "typesafe", models: %{"jev-latest" => model}},
        extra: String.duplicate("x", 1_048_577)
      })
    end)

    assert {:ok, %{{"jev", "jev-latest", "decisions"} => %{"output_per_million_tokens" => 0}},
            nil} =
             fetch(:models_dev, ~s("old"))
  end

  test "returns a conditional hit only when a validator was actually sent" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert get_req_header(conn, "if-none-match") == [~s(W/"current")]
      send_resp(conn, 304, "")
    end)

    assert fetch(:directory, ~s(W/"current")) == :not_modified
    Req.Test.expect(__MODULE__, fn conn -> send_resp(conn, 304, "") end)
    assert fetch(:directory) == :unavailable
  end

  test "rejects invalid snapshots, redirects, encoding, errors and timeouts without retry or private diagnostics" do
    for response <- [
          &Req.Test.transport_error(&1, :timeout),
          &send_resp(&1, 404, "private"),
          &send_resp(&1, 503, "private"),
          fn conn ->
            conn |> put_resp_header("location", "https://other.example") |> send_resp(302, "")
          end,
          &Req.Test.json(&1, %{invalid: 1}),
          &Req.Test.text(&1, JSON.encode!(@empty)),
          fn conn -> conn |> put_resp_content_type("application/json") |> send_resp(200, "{") end,
          fn conn ->
            conn |> put_resp_header("content-encoding", "gzip") |> Req.Test.json(@empty)
          end,
          fn conn ->
            Req.Test.json(conn, Map.put(@empty, "oversize", String.duplicate("x", 1_048_577)))
          end
        ] do
      Req.Test.expect(__MODULE__, response)
      assert fetch(:directory) == :unavailable
    end
  end

  test "a malformed or oversized tag does not prevent using valid prices" do
    for tag <- ["", "invalid", String.duplicate("x", 1025)] do
      Req.Test.expect(__MODULE__, fn conn ->
        conn |> put_resp_header("etag", tag) |> Req.Test.json(@empty)
      end)

      assert fetch(:directory) == {:ok, %{}, nil}
    end
  end

  defp assert_public(conn) do
    assert {conn.method, conn.scheme} == {"GET", :https}
    assert get_req_header(conn, "accept") == ["application/json"]

    for key <- ~w(authorization cookie x-vxpipe-version x-vxpipe-providers) do
      assert get_req_header(conn, key) == []
    end
  end

  defp fetch(source, etag \\ nil), do: Feed.fetch(source, etag, plug: {Req.Test, __MODULE__})
end
