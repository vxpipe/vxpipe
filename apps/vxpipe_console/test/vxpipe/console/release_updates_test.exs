defmodule Vxpipe.Console.ReleaseUpdatesTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Console.ReleaseUpdates

  test "navigation reads one shared result without waiting for a slow website" do
    owner = self()

    fetch = fn etag ->
      send(owner, {:fetch, self(), etag})

      receive do
        {:respond, result} -> result
      end
    end

    cache = start_cache(fetch: fetch, installed: "0.8.9")
    assert_receive {:fetch, worker, nil}
    assert ReleaseUpdates.cached(__MODULE__) == nil

    send(worker, {:respond, {:ok, "0.8.10", ~s("revision")}})
    _ = :sys.get_state(cache)
    expected = %{latest_version: "0.8.10", update_available: true}
    assert ReleaseUpdates.cached(__MODULE__) == expected
    assert ReleaseUpdates.cached(__MODULE__) == expected
    refute_received {:fetch, _, _}

    send(cache, :refresh)
    assert_receive {:fetch, worker, ~s("revision")}
    assert ReleaseUpdates.cached(__MODULE__) == expected
    send(worker, {:respond, :not_modified})
    _ = :sys.get_state(cache)
    assert ReleaseUpdates.cached(__MODULE__) == expected

    send(cache, :refresh)
    assert_receive {:fetch, worker, ~s("revision")}
    send(worker, {:respond, :unavailable})
    _ = :sys.get_state(cache)
    assert ReleaseUpdates.cached(__MODULE__) == nil

    send(cache, :refresh)
    assert_receive {:fetch, worker, nil}
    send(worker, {:respond, {:ok, "0.9.0", nil}})
    _ = :sys.get_state(cache)
    assert %{latest_version: "0.9.0", update_available: true} = ReleaseUpdates.cached(__MODULE__)
  end

  test "a raised HTTP error clears the cached result without restarting the worker" do
    cache =
      start_cache(
        installed: "0.8.9",
        fetch: fn
          nil -> {:ok, "0.8.10", "v1"}
          "v1" -> raise Req.TransportError, reason: :timeout
        end
      )

    _ = :sys.get_state(cache)
    assert %{update_available: true} = ReleaseUpdates.cached(__MODULE__)
    send(cache, :refresh)
    _ = :sys.get_state(cache)
    assert ReleaseUpdates.cached(__MODULE__) == nil
  end

  test "refreshes in the background without any page requests" do
    owner = self()

    fetch = fn _ ->
      send(owner, :checked)
      :unavailable
    end

    start_cache(fetch: fetch, interval: 20)
    assert_receive :checked
    assert_receive :checked, 1_000
  end

  test "an equal or older stable release is reported without advertising an update" do
    cache =
      start_cache(
        installed: "0.8.10",
        fetch: fn
          nil -> {:ok, "0.8.10", "v1"}
          "v1" -> {:ok, "0.8.9", "v2"}
        end
      )

    _ = :sys.get_state(cache)

    assert %{latest_version: "0.8.10", update_available: false} =
             ReleaseUpdates.cached(__MODULE__)

    send(cache, :refresh)
    _ = :sys.get_state(cache)
    assert %{latest_version: "0.8.9", update_available: false} = ReleaseUpdates.cached(__MODULE__)
  end

  test "a release candidate sees its corresponding stable release" do
    cache = start_cache(installed: "0.8.4-rc.1", fetch: fn _ -> {:ok, "0.8.4", nil} end)
    _ = :sys.get_state(cache)

    assert %{latest_version: "0.8.4", update_available: true} =
             ReleaseUpdates.cached(__MODULE__)
  end

  test "a missing cache or an unsolicited 304 leaves the banner absent" do
    assert ReleaseUpdates.cached(__MODULE__) == nil
    cache = start_cache(fetch: fn _ -> :not_modified end)
    _ = :sys.get_state(cache)
    assert ReleaseUpdates.cached(__MODULE__) == nil
  end

  defp start_cache(options),
    do: start_supervised!({ReleaseUpdates, Keyword.put(options, :name, __MODULE__)})
end
