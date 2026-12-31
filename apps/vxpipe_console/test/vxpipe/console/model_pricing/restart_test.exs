defmodule Vxpipe.Console.ModelPricing.RestartTest do
  use ExUnit.Case, async: false

  alias Vxpipe.Console.ModelPricing.Cache
  alias Vxpipe.Persistence.{ProviderCatalogStore, Repo}

  @repository {ProviderCatalogStore, Repo}
  @rates %{{"google", "gemini-2.5-flash", "llm"} => %{"input_per_million_tokens" => 0.3}}

  @daily %{
    "input_per_million_tokens" => 1.5,
    "output_per_million_tokens" => 7.5,
    "schedule" => %{
      "period" => %{"until" => "2027-01-01"},
      "rates" => %{"input_per_million_tokens" => 0.75, "output_per_million_tokens" => 3.75}
    }
  }
  @scheduled %{
    {"google", "gemini-3.5-flash", "llm"} => @daily,
    {"jev", "jev-preview", "decisions"} => %{
      "input_per_million_tokens" => 0.021,
      "schedule" => "variable"
    }
  }

  setup do
    if Process.whereis(Repo) == nil, do: start_supervised!(Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    clock = start_supervised!({Agent, fn -> ~U[2026-12-30 12:00:00.000000Z] end})
    %{clock: clock}
  end

  test "restarts use the remaining day for both prices and an empty catalog", %{clock: clock} do
    for {source, rates} <- [models_dev: @scheduled, directory: %{}] do
      start_cache(clock, source, {:ok, rates, ~s("current")})
      assert_received {:request, ^source, nil}
      stop_supervised!(__MODULE__)

      advance(clock, 23)
      worker = start_cache(clock, source, :not_modified)
      refute_received {:request, _, _}
      assert Cache.cached(__MODULE__) == rates

      advance(clock, 1)
      send(worker, :refresh)
      _ = :sys.get_state(worker)
      assert_received {:request, ^source, ~s("current")}
      stop_supervised!(__MODULE__)

      advance(clock, 23)
      start_cache(clock, source, :unavailable)
      refute_received {:request, _, _}
      assert Cache.cached(__MODULE__) == rates
      stop_supervised!(__MODULE__)
    end
  end

  test "a pre-schedule snapshot cannot supply flat prices or a validator even on its first day",
       %{clock: clock} do
    key = "model_prices:models_dev"

    data =
      JSON.encode!(%{
        etag: ~s("flat"),
        prices: [["google", "gemini-3.5-flash", "llm", Map.delete(@daily, "schedule")]]
      })

    :ok = ProviderCatalogStore.put(Repo, key, 1, data, Agent.get(clock, & &1))

    start_cache(clock, :models_dev, {:ok, @scheduled, ~s("scheduled")})
    assert_received {:request, :models_dev, nil}
    assert Cache.cached(__MODULE__) == @scheduled
    assert {:ok, _} = ProviderCatalogStore.fetch(Repo, key, 2)
  end

  test "invalid stored periods or prices invalidate the associated validator", %{clock: clock} do
    for invalid <- [
          put_in(@daily, ["schedule", "period"], %{"until" => "2027-02-29"}),
          put_in(@daily, ["schedule", "period"], %{"hours" => [["16:00", "12:00"]]}),
          put_in(@daily, ["schedule", "period"], %{"weekdays" => ["abc"]}),
          put_in(@daily, ["schedule", "period"], %{
            "from" => "2027-01-01",
            "until" => "2027-02-01"
          }),
          put_in(@daily, ["schedule", "period"], %{"holiday" => "CN"}),
          put_in(@daily, ["schedule", "rates", "input_per_million_tokens"], -1),
          put_in(@daily, ["schedule", "rates"], %{"per_minute" => 1}),
          Map.put(@daily, "schedule", %{})
        ] do
      data =
        JSON.encode!(%{etag: ~s("bad"), prices: [["google", "gemini-3.5-flash", "llm", invalid]]})

      :ok =
        ProviderCatalogStore.put(Repo, "model_prices:models_dev", 2, data, Agent.get(clock, & &1))

      start_cache(clock, :models_dev, :unavailable)
      assert_received {:request, :models_dev, nil}
      assert Cache.cached(__MODULE__) == %{}
      stop_supervised!(__MODULE__)
    end
  end

  test "a failed revalidation followed by a restart cannot restore expired prices or validators",
       %{clock: clock} do
    start_cache(clock, :models_dev, {:ok, @rates, ~s("old")})
    assert_received {:request, :models_dev, nil}
    stop_supervised!(__MODULE__)
    worker = start_cache(clock, :models_dev, :unavailable)
    refute_received {:request, _, _}

    advance(clock, 24)
    send(worker, :refresh)
    _ = :sys.get_state(worker)
    assert_received {:request, :models_dev, ~s("old")}
    assert Cache.cached(__MODULE__) == %{}
    stop_supervised!(__MODULE__)

    start_cache(clock, :models_dev, :unavailable)
    assert_received {:request, :models_dev, nil}
    assert Cache.cached(__MODULE__) == %{}
  end

  test "an unreadable or misplaced catalog cannot supply prices for another source",
       %{clock: clock} do
    for data <- [
          "{",
          JSON.encode!(%{
            etag: ~s("wrong"),
            prices: [["google", "chat", "llm", %{"input_per_million_tokens" => 1}]]
          }),
          JSON.encode!(%{
            etag: nil,
            prices: [["google", "live", "speech_to_speech", %{"per_minute" => -1}]]
          })
        ] do
      :ok =
        ProviderCatalogStore.put(Repo, "model_prices:directory", 1, data, Agent.get(clock, & &1))

      start_cache(clock, :directory, :unavailable)
      assert_received {:request, :directory, nil}
      assert Cache.cached(__MODULE__) == %{}
      stop_supervised!(__MODULE__)
    end
  end

  test "a stored validator must meet the same requirements as a remote one", %{clock: clock} do
    data = JSON.encode!(%{etag: "invalid", prices: []})

    :ok =
      ProviderCatalogStore.put(Repo, "model_prices:directory", 1, data, Agent.get(clock, & &1))

    worker = start_cache(clock, :directory, :unavailable)
    refute_received {:request, _, _}
    advance(clock, 24)
    send(worker, :refresh)
    _ = :sys.get_state(worker)
    assert_received {:request, :directory, nil}
  end

  test "unavailable storage leaves a successful in-memory snapshot usable for its full day",
       %{clock: clock} do
    worker = start_cache(clock, :models_dev, {:ok, @rates, nil}, {__MODULE__, self()})
    assert_received :read_failed
    assert_received {:request, :models_dev, nil}
    assert_received :write_failed
    advance(clock, 23)
    send(worker, :refresh)
    _ = :sys.get_state(worker)
    refute_received {:request, _, _}
    assert Cache.cached(__MODULE__) == @rates
  end

  def fetch(owner, _, _, :public) do
    send(owner, :read_failed)
    exit(:unavailable)
  end

  def put(owner, _, _, _, _, :public) do
    send(owner, :write_failed)
    raise "unavailable"
  end

  defp advance(clock, hours), do: Agent.update(clock, &DateTime.add(&1, hours, :hour))

  defp start_cache(clock, source, response, repo \\ @repository) do
    owner = self()

    fetch = fn ^source, tag ->
      send(owner, {:request, source, tag})
      response
    end

    worker =
      start_supervised!(
        {Cache,
         name: __MODULE__,
         source: source,
         fetch: fetch,
         now: fn -> Agent.get(clock, & &1) end,
         repository: repo}
      )

    _ = :sys.get_state(worker)
    worker
  end
end
