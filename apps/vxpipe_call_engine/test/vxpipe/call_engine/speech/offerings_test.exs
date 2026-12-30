defmodule Vxpipe.CallEngine.Speech.OfferingsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Speech.{Models, Offerings, Protocols, STTOfferings}

  test "installed lookup requires all three key fields, even when a host serves multiple capabilities" do
    assert {:ok, offer} = Offerings.resolve(:stt, "deepgram", "flux-general-multi")
    assert offer.capability == :stt
    assert offer.provider == :deepgram
    assert offer.id == offer.upstream
    assert offer.model == Models.Flux
    assert offer.variant == :multi
    assert offer.protocol == Protocols.Flux
    assert offer.default

    for {kind, host, id} <- [
          {:tts, "deepgram", offer.id},
          {:stt, "other", offer.id},
          {:stt, "deepgram", "flux-general-future"},
          {:stt, "deepgram", "flux"},
          {:llm, "deepgram", offer.id}
        ] do
      assert {:error, :unsupported_capability} = Offerings.resolve(kind, host, id)
    end
  end

  test "declaration order survives validation independently of the catalog default" do
    host = %{
      provider: :private,
      protocols: [Protocols.Flux],
      encodings: [:linear16],
      controls: [],
      max_hints: :all,
      vad: false
    }

    defaults = [
      protocol: Protocols.Flux,
      encodings: [:linear16],
      controls: [],
      max_hints: 0,
      vad: false
    ]

    en = %{
      id: "z",
      model: Models.Flux,
      variant: :english,
      upstream: "@host/en",
      default: false,
      settings: []
    }

    multi = %{en | id: "a", upstream: "@host/multi", variant: :multi, default: true}

    for entries <- [[en, multi], [multi, en]] do
      assert {:ok, catalog} = STTOfferings.new(host, defaults, entries)
      assert Enum.map(catalog, & &1.id) == Enum.map(entries, & &1.id)

      assert {:ok, %{default: true, upstream: "@host/multi"}} =
               Offerings.fetch(catalog, :stt, "private", "a")

      assert {:error, :unsupported_capability} = Offerings.fetch(catalog, :tts, "private", "a")
    end

    for invalid <- [
          %{en | id: "a"},
          %{en | default: true},
          %{en | upstream: " "},
          Map.put(en, :capability, :tts)
        ] do
      assert {:error, :invalid_offering} = STTOfferings.new(host, defaults, [invalid, multi])
    end
  end

  test "a capability resolver cannot substitute model identity or defaults" do
    entry = %{
      id: "a",
      model: Models.Flux,
      variant: :english,
      default: true,
      upstream: "upstream",
      settings: []
    }

    offer = Map.merge(entry, %{capability: :stt, provider: :host})

    for {field, value} <- [
          id: "b",
          model: Other,
          variant: :multi,
          upstream: "wrong",
          default: false,
          provider: :other,
          capability: :tts
        ] do
      resolve = fn _ -> {:ok, Map.put(offer, field, value)} end
      assert {:error, :invalid_offering} = Offerings.build(:stt, :host, [entry], resolve)
    end
  end
end
