defmodule Vxpipe.CallEngine.Speech.RecognitionOfferingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{ConversationLanguages, Models, Offering, Offerings, Recognition}
  alias Vxpipe.Providers.Soniox.{STT, STTSession}

  @host %{provider: :private_voice, capability: :stt, protocols: [STT], limits: [max_hints: 1]}
  @entry %{
    id: "automatic",
    model: Models.SonioxSTT,
    variant: :v6,
    upstream: "@voice/v6",
    default: true,
    settings: [max_hints: 0, vad: false]
  }
  @defaults [protocol: STT, max_hints: 1]

  test "a second host can serve the same recognition model with no selectable languages" do
    assert {:ok, direct} = Offerings.resolve(:stt, "soniox", "stt-rt-v6")
    assert {:ok, [restricted]} = Offering.new(@host, @defaults, [@entry])
    assert direct.model == restricted.model
    assert direct.variant == restricted.variant
    assert direct.session == STTSession
    assert restricted.protocol == STT
    assert {:error, _} = Offerings.resolve(:stt, "private_voice", "automatic")
    assert is_nil(Offering.languages(restricted))

    prefs = ["cmn-Hans", "es-MX", "en", "es"]
    assert Offering.hints(restricted, prefs) == []
    assert Offering.hints(direct, prefs) == ~w(zh es en)
    assert ConversationLanguages.resolve(prefs, :stt, "soniox", "stt-rt-v6") == ~w(zh es en)

    assert {:error, _} = Offering.selection_options(restricted, selection(restricted, ["es"]))

    assert {:error, _} =
             Offering.selection_options(restricted, %{selection(restricted) | vad: true})

    assert {:error, _} = Offering.selection_options(restricted, selection(direct))
    assert {:ok, options} = Offering.selection_options(restricted, selection(restricted))
    assert {:ok, descriptor} = Recognition.configure(restricted, options)
    assert descriptor.usage_identity.provider == :private_voice
    assert descriptor.usage_identity.model == "automatic"
    assert descriptor.finite_input?
    assert descriptor.readiness == :initialized
    request = STT.start_payload(restricted, descriptor.settings) |> JSON.decode!()
    assert request["model"] == "@voice/v6"
    refute Map.has_key?(request, "language_hints")
  end

  test "whole-field settings are local across declaration order and concurrent model choices" do
    sibling = %{@entry | id: "hint", default: false, settings: [vad: false]}

    for declarations <- [[@entry, sibling], [sibling, @entry]] do
      assert {:ok, catalog} = Offering.new(@host, @defaults, declarations)

      results =
        Task.async_stream(
          catalog,
          fn offer ->
            {offer.id, Offering.hints(offer, ["es", "en"]), offer.rules.vad}
          end,
          timeout: 5000
        )
        |> Map.new(fn {:ok, {id, hints, vad}} -> {id, {hints, vad}} end)

      assert results == %{"hint" => {["es"], false}, "automatic" => {[], false}}
    end
  end

  test "unsupported limits and private choices fail at declaration or selection" do
    for settings <- [
          [max_hints: 2],
          [max_hints: -1],
          [languages: ["unknown"]],
          [vad: true, vad: false],
          [controls: [:force_end_turn]],
          [protocol: String],
          [session: STTSession],
          [unknown: false]
        ] do
      assert {:error, :invalid_offering} =
               Offering.new(@host, @defaults, [%{@entry | settings: settings}])
    end

    for entry <- [%{@entry | variant: :v7}, %{@entry | model: String}] do
      assert {:error, :invalid_offering} = Offering.new(@host, @defaults, [entry])
    end

    assert {:ok, direct} = Offerings.resolve(:stt, "soniox", "stt-rt-v6")

    for key <- ["protocol", "endpoint", "wire_module", "upstream", "vad"] do
      input = %{selection(direct) | options: %{key => "injected"}}
      assert {:error, _} = Offering.selection_options(direct, input)
    end
  end

  # Trusted protocol fixture with tighter limits than either host or model.
  def speech_protocol, do: %{STT.speech_protocol() | vad: false, max_hints: 0}
  defdelegate new(options), to: STT
  defdelegate settings(config), to: STT

  test "a variant may only switch to an equivalent or narrower protocol within its limits" do
    host = %{@host | protocols: [STT, __MODULE__]}
    restricted = %{@entry | settings: [protocol: __MODULE__, vad: false, max_hints: 0]}
    assert {:ok, [%{protocol: __MODULE__}]} = Offering.new(host, @defaults, [restricted])

    for overrides <- [[vad: false], [max_hints: 0]] do
      entry = %{@entry | settings: [protocol: __MODULE__] ++ overrides}
      assert {:error, :invalid_offering} = Offering.new(host, @defaults, [entry])
    end
  end

  test "a saved sample rate and the low-level atom encoding stay distinct" do
    input = %{provider: "soniox", model: "stt-rt-v6"}

    assert {:ok, _} =
             CapabilitySelection.new(
               Map.put(input, :options, %{sample_rate: 16_000}),
               :speech_to_text,
               []
             )

    assert {:error, _} =
             CapabilitySelection.new(
               Map.put(input, :options, %{encoding: "linear16"}),
               :speech_to_text,
               []
             )

    assert {:ok, _} = STTSession.configure(encoding: :linear16)
  end

  test "a protocol cannot borrow the model's language allowance or VAD support" do
    rules = Models.SonioxSTT.variant(:v6)
    profile = Map.merge(STT.speech_protocol(), %{vad: false, max_hints: 0})
    refute Recognition.compatible?(rules, profile)
    refute Recognition.compatible?(%{rules | vad: false}, profile)
    refute Recognition.compatible?(%{rules | max_hints: 0}, profile)
    assert Recognition.compatible?(%{rules | max_hints: 0, vad: false}, profile)
    refute Recognition.protocol?(%{profile | auth: :unsupported})
    refute Recognition.protocol?(%{profile | transport: {:wire, String}})

    refute Recognition.protocol?(%{
             profile
             | transport: {:wire, Vxpipe.Providers.Cartesia.STTSocket}
           })

    refute Recognition.protocol?(%{profile | session: String})
    refute Recognition.protocol?(%{profile | controls: [:force_end_turn]})
  end

  test "a cumulative stream has no implicit VAD authorization on a second host" do
    assert {:ok, direct} = Offerings.resolve(:stt, "soniox", "stt-rt-v6")
    assert {:ok, _} = Offering.selection_options(direct, %{selection(direct) | vad: true})

    for settings <- [[], [vad: true]] do
      entry = %{@entry | settings: settings}
      assert {:error, :invalid_offering} = Offering.new(@host, @defaults, [entry])
      lookalike = %{entry | id: direct.id, upstream: direct.id}
      assert {:error, :invalid_offering} = Offering.new(@host, @defaults, [lookalike])

      assert {:error, :invalid_offering} =
               Offering.new(%{@host | provider: :soniox}, @defaults, [entry])
    end
  end

  test "a two-way session with matching arities is not a recognition protocol" do
    profile = %{
      STT.speech_protocol()
      | session: Vxpipe.Providers.Google.DuplexSession,
        controls: [],
        vad: false
    }

    refute Recognition.protocol?(profile)
  end

  test "a foreign native config cannot enter the Flux streaming runtime" do
    assert {:error, :invalid_configuration} =
             Vxpipe.CallEngine.SpeechToTextRuntime.provider({STTSession, %URI{}}, [])

    assert {:error, :invalid_usage_identity} =
             Vxpipe.CallEngine.SpeechToTextRuntime.usage_identity(STTSession, %URI{})
  end

  defp selection(offer, languages \\ []) do
    %CapabilitySelection{
      kind: :speech_to_text,
      provider: Atom.to_string(offer.provider),
      model: offer.id,
      credential_name: "default",
      options: %{},
      provider_options: %{},
      languages: languages
    }
  end
end
