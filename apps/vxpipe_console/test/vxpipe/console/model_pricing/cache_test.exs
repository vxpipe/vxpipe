defmodule Vxpipe.Console.ModelPricing.CacheTest do
  use ExUnit.Case, async: true
  alias Vxpipe.Console.ModelPricing.Cache

  @language %{{"google", "chat", "llm"} => %{"input_per_million_tokens" => 1}}
  @speech %{{"google", "live", "speech_to_speech"} => %{"per_minute" => 0.1}}

  setup do
    clock = start_supervised!({Agent, fn -> ~U[2026-12-30 12:00:00.000000Z] end})
    %{clock: clock}
  end

  test "a snapshot and each 304 last a full day, even for empty speech prices", %{clock: clock} do
    owner = self()

    for {source, name, rates} <- [
          {:models_dev, __MODULE__.DailyLanguage, @language},
          {:directory, __MODULE__.DailySpeech, %{}}
        ] do
      fetch = fn ^source, tag ->
        send(owner, {:fetched, source, tag})
        if tag, do: :not_modified, else: {:ok, rates, ~s("daily")}
      end

      cache =
        start_supervised!(
          {Cache, name: name, source: source, fetch: fetch, now: fn -> Agent.get(clock, & &1) end}
        )

      assert_receive {:fetched, ^source, nil}
      _ = :sys.get_state(cache)

      for _ <- 1..2 do
        advance(clock, cache, :timer.hours(1))
        advance(clock, cache, :timer.hours(23) - 1)
        refute_received {:fetched, ^source, _}
        assert Cache.cached(name) == rates
        advance(clock, cache, 1)
        assert_received {:fetched, ^source, ~s("daily")}
        refute_received {:fetched, ^source, _}
      end
    end
  end

  test "the two source snapshots are independent, readable during refresh and never fetch on read",
       %{clock: clock} do
    assert Cache.cached(__MODULE__.Language) == %{}
    language = start_cache(clock, :models_dev, __MODULE__.Language)
    speech = start_cache(clock, :directory, __MODULE__.Speech)

    assert_receive {:fetch, :models_dev, nil}
    assert_receive {:fetch, :directory, nil}
    assert Cache.cached(__MODULE__.Language) == %{}
    respond(speech, {:ok, @speech, ~s("speech")})
    assert Cache.cached(__MODULE__.Speech) == @speech
    respond(language, {:ok, @language, ~s("language")})
    assert Cache.cached(__MODULE__.Language) == @language
    assert Cache.cached(__MODULE__.Speech) == @speech
    refute_received {:fetch, _, _}

    refresh_after(clock, language, :timer.hours(24))
    assert_receive {:fetch, :models_dev, ~s("language")}
    assert Cache.cached(__MODULE__.Language) == @language
    respond(language, :not_modified)
    assert Cache.cached(__MODULE__.Language) == @language

    refresh_after(clock, speech, :timer.hours(24))
    assert_receive {:fetch, :directory, ~s("speech")}
    respond(speech, :unavailable)
    assert Cache.cached(__MODULE__.Speech) == %{}
    assert Cache.cached(__MODULE__.Language) == @language

    refresh_after(clock, speech, :timer.hours(24))
    assert_receive {:fetch, :directory, nil}
    respond(speech, {:ok, @speech, nil})
    assert Cache.cached(__MODULE__.Speech) == @speech
    refresh_after(clock, speech, :timer.hours(24))
    assert_receive {:fetch, :directory, nil}
    respond(speech, :not_modified)
    assert Cache.cached(__MODULE__.Speech) == %{}
  end

  test "a replacement removes withdrawn prices and a valid empty catalog can be revalidated", %{
    clock: clock
  } do
    cache = start_cache(clock, :directory, __MODULE__.Speech)
    assert_receive {:fetch, :directory, nil}
    respond(cache, {:ok, @speech, nil})

    refresh_after(clock, cache, :timer.hours(24))
    assert_receive {:fetch, :directory, nil}
    respond(cache, {:ok, %{}, ~s("empty")})
    assert Cache.cached(__MODULE__.Speech) == %{}

    refresh_after(clock, cache, :timer.hours(24))
    assert_receive {:fetch, :directory, ~s("empty")}
    respond(cache, :not_modified)
    assert Cache.cached(__MODULE__.Speech) == %{}
  end

  defp start_cache(clock, source, name) do
    owner = self()

    fetch = fn source, tag ->
      send(owner, {:fetch, source, tag})

      receive do
        {:result, result} -> result
      end
    end

    start_supervised!(
      {Cache, source: source, name: name, fetch: fetch, now: fn -> Agent.get(clock, & &1) end}
    )
  end

  defp advance(clock, cache, elapsed) do
    refresh_after(clock, cache, elapsed)
    _ = :sys.get_state(cache)
  end

  defp refresh_after(clock, cache, elapsed) do
    Agent.update(clock, &DateTime.add(&1, elapsed, :millisecond))
    send(cache, :refresh)
  end

  defp respond(cache, result) do
    send(cache, {:result, result})
    _ = :sys.get_state(cache)
  end
end
