defmodule Vxpipe.Console.ModelPricing.CacheTest do
  use ExUnit.Case, async: true
  alias Vxpipe.Console.ModelPricing.Cache

  @language %{{"google", "chat", "llm"} => %{"input_per_million_tokens" => 1}}
  @speech %{{"google", "live", "speech_to_speech"} => %{"per_minute" => 0.1}}

  test "the two source snapshots are independent, readable during refresh and never fetch on read" do
    assert Cache.cached(__MODULE__.Language) == %{}
    language = start_cache(:models_dev, __MODULE__.Language)
    speech = start_cache(:directory, __MODULE__.Speech)

    assert_receive {:fetch, :models_dev, nil}
    assert_receive {:fetch, :directory, nil}
    assert Cache.cached(__MODULE__.Language) == %{}
    respond(speech, {:ok, @speech, ~s("speech")})
    assert Cache.cached(__MODULE__.Speech) == @speech
    respond(language, {:ok, @language, ~s("language")})
    assert Cache.cached(__MODULE__.Language) == @language
    assert Cache.cached(__MODULE__.Speech) == @speech
    refute_received {:fetch, _, _}

    send(language, :refresh)
    assert_receive {:fetch, :models_dev, ~s("language")}
    assert Cache.cached(__MODULE__.Language) == @language
    respond(language, :not_modified)
    assert Cache.cached(__MODULE__.Language) == @language

    send(speech, :refresh)
    assert_receive {:fetch, :directory, ~s("speech")}
    respond(speech, :unavailable)
    assert Cache.cached(__MODULE__.Speech) == %{}
    assert Cache.cached(__MODULE__.Language) == @language

    send(speech, :refresh)
    assert_receive {:fetch, :directory, nil}
    respond(speech, {:ok, @speech, nil})
    assert Cache.cached(__MODULE__.Speech) == @speech
    send(speech, :refresh)
    assert_receive {:fetch, :directory, nil}
    respond(speech, :not_modified)
    assert Cache.cached(__MODULE__.Speech) == %{}
  end

  test "a replacement removes withdrawn prices and a valid empty catalog can be revalidated" do
    cache = start_cache(:directory, __MODULE__.Speech)
    assert_receive {:fetch, :directory, nil}
    respond(cache, {:ok, @speech, nil})

    send(cache, :refresh)
    assert_receive {:fetch, :directory, nil}
    respond(cache, {:ok, %{}, ~s("empty")})
    assert Cache.cached(__MODULE__.Speech) == %{}

    send(cache, :refresh)
    assert_receive {:fetch, :directory, ~s("empty")}
    respond(cache, :not_modified)
    assert Cache.cached(__MODULE__.Speech) == %{}
  end

  defp start_cache(source, name) do
    owner = self()

    fetch = fn source, tag ->
      send(owner, {:fetch, source, tag})

      receive do
        {:result, result} -> result
      end
    end

    start_supervised!({Cache, source: source, name: name, fetch: fetch})
  end

  defp respond(cache, result) do
    send(cache, {:result, result})
    _ = :sys.get_state(cache)
  end
end
