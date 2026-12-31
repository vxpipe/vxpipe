defmodule Vxpipe.Console.ModelPricing.CatalogTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Console.ModelPricing.Catalog

  test "maps exact models.dev IDs and retains zero and partial text token rates" do
    id = "accounts/fireworks/models/nemotron-lightning-3p5-30b-a3b"

    data = %{
      "fireworks-ai" => provider("fireworks-ai", [chat(id, 0.05, 0.2)]),
      "fireworks" => provider("fireworks", [chat(id, 999, 999)]),
      "zenmux" => provider("zenmux", [chat("openai/gpt-5", 1.25, 10)]),
      "openai" => provider("openai", [chat("input-only", 0, nil), chat("output-only", -1, 0.5)])
    }

    assert {:ok, prices} = Catalog.parse(:models_dev, data)

    assert prices == %{
             {"fireworks", id, "llm"} => tokens(0.05, 0.2),
             {"zenmux", "openai/gpt-5", "llm"} => tokens(1.25, 10),
             {"openai", "input-only", "llm"} => %{"input_per_million_tokens" => 0},
             {"openai", "output-only", "llm"} => %{"output_per_million_tokens" => 0.5}
           }
  end

  test "checks the Decisions API on all four models, including OpenAI chat and TypeSafe aliases" do
    luna = chat("gpt-6-luna", 0.1, 0.5) |> put_in(["api", "decisions"], %{})
    google = decision("gemini-decision-1", "gemini-decisions", 0.1)
    jev = for id <- ~w(jev-1.14.0 jev-latest), do: decision(id, "systemone", 0.042)

    data = %{
      "openai" => provider("openai", [luna, chat("other", 1, 2)]),
      "google" => provider("google", [google, decision("wrong-api", "systemone", 7)]),
      "typesafe" => provider("typesafe", jev),
      "jev" => provider("jev", [decision("jev-latest", "systemone", 100)])
    }

    assert {:ok, prices} = Catalog.parse(:models_dev, data)

    assert prices == %{
             {"openai", "gpt-6-luna", "llm"} => tokens(0.1, 0.5),
             {"openai", "gpt-6-luna", "decisions"} => tokens(0.1, 0.5),
             {"openai", "other", "llm"} => tokens(1, 2),
             {"google", "gemini-decision-1", "decisions"} => tokens(0.1, 0),
             {"jev", "jev-latest", "decisions"} => tokens(0.042, 0),
             {"jev", "jev-1.14.0", "decisions"} => tokens(0.042, 0)
           }
  end

  test "a one-sided Jev Decisions override preserves free output and the exact start date" do
    change = %{"when" => %{"date" => %{"gte" => "2027-01-01"}}, "price" => 0.042}

    model =
      decision("jev-1.16.0", "systemone", 0.021)
      |> put_in(["cost", "text", "input", "overrides"], [change])

    data = %{"typesafe" => provider("typesafe", [model])}
    assert {:ok, prices} = Catalog.parse(:models_dev, data)

    assert prices[{"jev", "jev-1.16.0", "decisions"}] ==
             Map.put(tokens(0.021, 0), "schedule", %{
               "period" => %{"from" => "2027-01-01"},
               "rates" => tokens(0.042, 0)
             })
  end

  test "ignores speech, incompatible protocols, unsupported units and malformed models independently" do
    models = [
      chat("kept", 1, 2),
      %{chat("speech", 1, 2) | "type" => "speech"},
      %{chat("no-api", 1, 2) | "api" => %{}},
      %{chat("missing", 1, 2) | "cost" => nil},
      chat("wrong-unit", 1, 2) |> put_in(["cost", "text", "input", "unit"], "character"),
      chat("text-prices", "3", "0")
    ]

    original = provider("google", models)

    corrupt = %{
      original
      | "models" => Map.merge(original["models"], %{"bad" => nil, "typo" => chat("real", 1, 2)})
    }

    assert {:ok, prices} =
             Catalog.parse(:models_dev, %{
               "google" => corrupt,
               "openai" => %{"models" => "not a map"},
               "zenmux" => provider("openai", [chat("wrong-provider", 0, 0)])
             })

    assert prices == %{
             {"google", "kept", "llm"} => tokens(1, 2),
             {"google", "wrong-unit", "llm"} => %{"output_per_million_tokens" => 2}
           }
  end

  test "the directory supplies only the installed speech capabilities, with no cross-source fallback" do
    rates = %{"per_minute" => 0.02}
    audio = %{"audio_input_per_million_tokens" => 3, "audio_output_per_million_tokens" => 12}

    speech =
      directory(%{
        "google" => %{
          "models" => %{
            "shared/id" => %{
              "speech_to_text" => rates,
              "speech_to_speech" => audio,
              "llm" => tokens(999, 999),
              "decisions" => tokens(999, 999)
            },
            "missing-chat" => %{"llm" => tokens(999, 999)}
          }
        },
        "deepgram" => %{
          "models" => %{
            "flux" => %{
              "text_to_speech" => %{"per_thousand_characters" => 0},
              "speech_to_speech" => rates
            }
          }
        },
        "uninstalled" => %{"models" => %{"live" => %{"speech_to_text" => rates}}}
      })

    assert {:ok, speech_prices} = Catalog.parse(:directory, speech)

    assert speech_prices == %{
             {"google", "shared/id", "speech_to_text"} => rates,
             {"google", "shared/id", "speech_to_speech"} => audio,
             {"deepgram", "flux", "text_to_speech"} => %{"per_thousand_characters" => 0}
           }

    language = %{
      "google" =>
        provider("google", [
          chat("shared/id", 1, 2),
          %{chat("missing-audio", 999, 999) | "type" => "realtime"}
        ])
    }

    assert {:ok, language_prices} = Catalog.parse(:models_dev, language)
    assert language_prices == %{{"google", "shared/id", "llm"} => tokens(1, 2)}
  end

  test "keeps valid neighbors of invalid speech prices without making up units" do
    bad = [
      nil,
      [],
      %{},
      %{"per_minute" => -1},
      %{"per_minute" => "0.5"},
      %{"per_minute" => 1, "per_session" => 10},
      %{"per_minute" => nil}
    ]

    invalid =
      Map.new(Enum.with_index(bad), fn {rate, i} ->
        {to_string(i), %{"speech_to_text" => rate}}
      end)

    good = %{"per_request" => 0.1, "cached_input_per_million_tokens" => 0.25}

    models =
      Map.merge(invalid, %{
        "" => %{"speech_to_text" => good},
        "valid" => %{"speech_to_text" => good, "text_to_speech" => %{}},
        "broken" => []
      })

    assert {:ok, prices} =
             Catalog.parse(
               :directory,
               directory(%{"google" => %{"models" => models}, "deepgram" => nil})
             )

    assert prices == %{{"google", "valid", "speech_to_text"} => good}
  end

  test "distinguishes an empty USD directory from an unsupported or malformed catalog" do
    assert Catalog.parse(:directory, directory(%{})) == {:ok, %{}}

    for document <- [
          nil,
          [],
          %{},
          directory([]),
          %{directory(%{}) | "currency" => "EUR"},
          %{directory(%{}) | "schema_version" => 2}
        ] do
      assert Catalog.parse(:directory, document) == :error
      assert Catalog.parse(:models_dev, document) == :error
    end
  end

  defp directory(providers),
    do: %{"schema_version" => 1, "currency" => "USD", "providers" => providers}

  defp chat(id, input, output) do
    %{
      "id" => id,
      "type" => "chat",
      "api" => %{"chat-completions" => %{}},
      "cost" => %{
        "text" => %{
          "input" => %{"price" => input, "cache" => %{"read" => 0.01}},
          "output" => %{"price" => output, "unit" => "token"}
        }
      }
    }
  end

  defp decision(id, api, price),
    do: %{chat(id, price, 0) | "type" => "decision", "api" => %{api => %{}}}

  defp provider(id, models), do: %{"id" => id, "models" => Map.new(models, &{&1["id"], &1})}

  defp tokens(input, output),
    do: %{"input_per_million_tokens" => input, "output_per_million_tokens" => output}
end
