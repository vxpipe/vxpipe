defmodule Vxpipe.CallEngine.Speech.AlternateTwoWayTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.{Opening, OutputTranscript}
  alias Vxpipe.CallEngine.Flow.{CapabilitySelection, DataRequest, TranscriptRequirements}
  alias Vxpipe.CallEngine.PlanStartup.SpeechToSpeechActivation

  alias Vxpipe.CallEngine.Speech.{
    AlternateTwoWay,
    CapabilityTree,
    Event,
    NativeBinding,
    Offering,
    Offerings,
    ResponsePath,
    Session
  }

  alias Vxpipe.CallEngine.{SpeechToSpeechRuntime, TestCallStartup, TestTenantCredentialSource}

  @google [
    {"gemini-live-1", :live_1, AlternateTwoWay.Turns},
    {"gemini-4-live", :live_4, AlternateTwoWay.Turns},
    {"gemini-3.8-live", :live_3_8, AlternateTwoWay.Turns},
    {"gemini-live-duplex-1", :duplex_1, AlternateTwoWay.Continuous}
  ]

  @openai [
    {"gpt-live-1", :live_1, AlternateTwoWay.Delegated},
    {"gpt-live-1.1", :live_1_1, AlternateTwoWay.Delegated},
    {"gpt-live-1.2", :live_1_2, AlternateTwoWay.Delegated}
  ]

  @elevenlabs [
    {"eleven_realtime_v1_mini", :v1_mini, AlternateTwoWay.Realtime},
    {"eleven_realtime_v1_max", :v1_max, AlternateTwoWay.Realtime}
  ]

  @fish [
    {"realtime-1-mini", :mini_1, AlternateTwoWay.NarrowRealtime},
    {"live-3", :live_3, AlternateTwoWay.Reply}
  ]

  test "a private host can omit either native transcript independently of the model's reply owner" do
    for {session, input, output, llm} <- [
          {AlternateTwoWay.InputOnly, false, true, false},
          {AlternateTwoWay.OutputOnly, true, false, false},
          {AlternateTwoWay.AudioOnly, true, true, false},
          {AlternateTwoWay.Assisted, false, false, true},
          {AlternateTwoWay.AssistedInput, false, true, true},
          {AlternateTwoWay.AssistedOutput, true, false, true},
          {AlternateTwoWay.AssistedAudio, true, true, true}
        ] do
      assert {:ok, [offer]} = session.offerings()

      assert %{requires_input_stt: ^input, requires_output_stt: ^output, requires_llm: ^llm} =
               Offerings.public_model(offer)

      assert {:ok, descriptor} = session.configure(model: offer.id)
      assert descriptor.input_transcript? == not input
      assert descriptor.output_transcript? == not output
      assert {:error, _} = Offerings.for_selection(:sts, "guest", offer.id)
      assert {:error, _} = Offerings.resolve(:sts, "google", offer.id)
      assert {:ok, ^offer} = Offerings.for_selection(:sts, "google", offer.id)

      assert {:ok, %{requires_input_stt: false, requires_output_stt: false}} =
               Offerings.public_model(:sts, "google", "gemini-live-1")
    end
  end

  test "selection-only agent reasoning does not itself require an input recognizer" do
    selection = %{provider: "google", model: "test-assisted", options: %{}}
    assert ResponsePath.resolve(:speech_to_speech, selection) == :speech_with_llm

    assert %{caller: :sts, required_by: [], outputs: %{"host" => :sts}} =
             TranscriptRequirements.resolve([{"host", :speech_to_speech, selection}], nil)
  end

  test "transcript-end settlement requires native output in both profile and descriptor" do
    alias Vxpipe.CallEngine.Speech.{Descriptor, TwoWay}
    assert {:ok, [offer | _]} = AlternateTwoWay.Realtime.offerings()
    wire = offer.protocol.speech_protocol()
    assert {:ok, descriptor} = offer.session.configure(model: offer.id)
    assert descriptor.output_settlement == :transcript_end

    refute TwoWay.compatible?(offer.rules, %{
             wire
             | profile: %{wire.profile | output_transcript?: false}
           })

    assert {:error, :invalid_descriptor} =
             Descriptor.validate(%{descriptor | output_transcript?: false})

    assert {:ok, local} = Offerings.for_selection(:sts, "morse_code", "morse")
    protocol = local.protocol.speech_protocol()

    refute TwoWay.compatible?(local.rules, %{
             protocol
             | profile: %{protocol.profile | output_transcript?: false}
           })
  end

  test "a configured descriptor must match its promised streams before connecting" do
    for side <- [:input_transcript?, :output_transcript?, nil] do
      # A close notification can precede release of the scope's two slots.
      tree = start_supervised!({CapabilityTree, owner: self()}, id: {CapabilityTree, side})

      assert {:ok, allocation, :starting} =
               Session.start(CapabilityTree.scope(tree),
                 provider: __MODULE__,
                 options: [drop: side],
                 private: [observer: self()]
               )

      assert_receive {:vxpipe_speech_closed, ^allocation, :initialization_failed}, 1_000

      if is_nil(side),
        do: assert_received(:connection_attempt),
        else: refute_received(:connection_attempt)
    end
  end

  defdelegate profile(), to: AlternateTwoWay.Turns

  def configure(drop: nil), do: AlternateTwoWay.Turns.configure(model: "gemini-live-1")

  def configure(drop: side) do
    {:ok, descriptor} = AlternateTwoWay.Turns.configure(model: "gemini-live-1")
    {:ok, Map.replace!(descriptor, side, false)}
  end

  def start_link(options) do
    send(options |> Keyword.fetch!(:private) |> Keyword.fetch!(:observer), :connection_attempt)
    {:error, :stop}
  end

  test "a new language limit on guest Mini cannot change Live 3 or the primary host" do
    for order <- [:forward, :reverse] do
      assert {:ok, entries} = AlternateTwoWay.offerings(order)
      assert {:ok, mini} = Offerings.fetch(entries, :sts, "guest", "realtime-1-mini")
      assert {:ok, live} = Offerings.fetch(entries, :sts, "guest", "live-3")
      assert {:ok, primary} = Offerings.resolve(:sts, "fish_audio", mini.id)
      assert {:ok, _} = mini.session.configure(model: mini.id, language: "en-US")
      assert {:error, _} = mini.session.configure(model: mini.id, language: "fr")
      assert {:ok, _} = live.session.configure(model: live.id, language: "fr")
      assert {:ok, _} = primary.session.configure(model: mini.id, language: "fr")
      assert {:ok, _} = mini.session.configure(model: mini.id)
      assert Offering.hints(mini, ["fr", "en-US"]) == ["en-US"]
      assert Offering.hints(live, ["fr", "en-US"]) == ["fr"]
      assert Offering.hints(primary, ["fr", "en-US"]) == ["fr"]
    end
  end

  test "a Realtime language limit applies only to guest Max, including direct session syntax" do
    for order <- [:forward, :reverse] do
      assert {:ok, entries} = AlternateTwoWay.offerings(order)
      assert {:ok, limited} = Offerings.fetch(entries, :sts, "guest", "eleven_realtime_v1_max")
      assert {:ok, sibling} = Offerings.fetch(entries, :sts, "guest", "eleven_realtime_v1_mini")
      assert {:ok, direct} = Offerings.resolve(:sts, "elevenlabs", limited.id)
      assert Offering.hints(limited, ["pt-BR", "en-US"]) == ["en"]

      for code <- ["fr-ca", "pt-br"] do
        assert {:error, _} = limited.session.configure(model: limited.id, language: code)
        assert {:ok, _} = sibling.session.configure(model: sibling.id, language: code)
        assert {:ok, _} = direct.session.configure(model: direct.id, language: code)
      end

      assert {:error, _} =
               Offering.selection_options(limited, selection(limited.id, %{}, ["pt-br"]))

      assert {:ok, _} = Offering.selection_options(sibling, selection(sibling.id, %{}, ["pt-br"]))
    end
  end

  test "another host can replace one backend default without changing its siblings or direct host" do
    for order <- [:forward, :reverse] do
      assert {:ok, entries} = AlternateTwoWay.offerings(order)

      for {id, direct, guest} <- [
            {"gpt-live-1", "gpt-5", "gpt-5"},
            {"gpt-live-1.1", "gpt-6-luna", "guest-model"},
            {"gpt-live-1.2", "gpt-6-luna", "gpt-6-luna"}
          ] do
        assert {:ok, offer} = Offerings.fetch(entries, :sts, "guest", id)
        assert {:ok, primary} = Offerings.resolve(:sts, "openai", id)
        assert primary.rules.backend_default == direct
        assert offer.rules.backend_default == guest
        assert {:error, _} = Offerings.resolve(:sts, "guest", id)

        for {options, backend} <- [{%{}, guest}, {%{"backend_model" => "manual"}, "manual"}] do
          assert {:ok, {_, config}, _settings} = prepare(offer, options)
          assert config.public == [model: id, voice: "marin", backend_model: backend]
        end

        for bad <- [nil, "not allowed"] do
          assert {:error, _} =
                   Vxpipe.CallEngine.Speech.TwoWay.narrow(
                     offer.rules,
                     [backend_default: bad],
                     offer
                   )
        end
      end
    end
  end

  test "a second host narrows exactly one sibling while retaining the other language and turn controls" do
    assert {:ok, first} = AlternateTwoWay.offerings()
    assert {:ok, last} = AlternateTwoWay.offerings(:reverse)
    assert first == Enum.reverse(last)

    for entries <- [first, last] do
      fetch = fn id ->
        {:ok, offer} = Offerings.fetch(entries, :sts, "guest", id)
        offer
      end

      limited = fetch.("gemini-4-live")
      other = fetch.("gemini-live-1")
      prefs = ["fr", "en-US"]
      assert Offering.hints(limited, prefs) == ["en-US"]
      assert Offering.hints(other, prefs) == ["fr"]

      for {options, languages} <- [{%{"turn_control" => "external"}, []}, {%{}, ["fr"]}] do
        assert {:error, _} =
                 Offering.selection_options(limited, selection(limited.id, options, languages))

        assert {:ok, _} =
                 Offering.selection_options(other, selection(other.id, options, languages))

        assert {:ok, direct} = Offerings.resolve(:sts, "google", limited.id)

        assert {:ok, _} =
                 Offering.selection_options(direct, %{
                   selection(limited.id, options, languages)
                   | provider: "google"
                 })
      end

      assert {:error, _} = Offerings.resolve(:sts, "guest", limited.id)
      assert {:error, _} = Offerings.fetch(entries, :sts, "guest", "gemini-live-1-next")
    end
  end

  for {host, cases} <- [
        {"google", @google},
        {"openai", @openai},
        {"elevenlabs", @elevenlabs},
        {"fish_audio", @fish}
      ],
      {id, variant, protocol} <- cases do
    @tag id: id, variant: variant, protocol: protocol, host: host
    test "#{id} on a different protocol binds its own wire identity and starts under its own credential",
         ctx do
      assert {:ok, all} = AlternateTwoWay.offerings()
      assert {:ok, offer} = Offerings.fetch(all, :sts, "guest", ctx.id)
      assert offer.variant == ctx.variant and offer.protocol == ctx.protocol
      assert {:ok, primary} = Offerings.resolve(:sts, ctx.host, ctx.id)
      assert primary.model == offer.model and primary.variant == offer.variant
      refute primary.protocol == offer.protocol
      assert DataRequest.accepts_notices?(offer) == (ctx.variant != :duplex_1)
      assert DataRequest.accepts_notices?(ctx.host, ctx.id) == (ctx.variant != :duplex_1)

      opening = %{
        provider: offer.session,
        fixed_opening?: true,
        opening_turn: :one,
        active_output: %{
          provider_turn: :one,
          generation_done?: true,
          pending_text: nil,
          fragments: []
        }
      }

      assert Opening.audio_only?(opening) == (ctx.protocol == AlternateTwoWay.Turns)

      assert Opening.audio_only?(%{opening | provider: primary.session}) ==
               (ctx.protocol == AlternateTwoWay.Turns)

      refute Opening.audio_only?(%{opening | opening_turn: :other})

      offer |> boot() |> exercise()
    end
  end

  test "agent-authored replies need response-start evidence without a Flow opt-in" do
    alias Vxpipe.CallEngine.Speech.TwoWay
    assert {:ok, entries} = AlternateTwoWay.offerings()
    assert {:ok, offer} = Offerings.fetch(entries, :sts, "guest", "live-3")
    wire = offer.protocol.speech_protocol()
    assert TwoWay.compatible?(offer.rules, wire)
    optional = %{wire.profile | response_start: :optional}
    refute TwoWay.compatible?(offer.rules, %{wire | profile: optional})
  end

  test "the host-authored reply path binds speech without publishing the private prompt or tools" do
    assert {:ok, entries} = AlternateTwoWay.offerings()
    assert {:ok, offer} = Offerings.fetch(entries, :sts, "guest", "live-3")
    assert [%{requires_llm: true, id: "live-3"}] = offer.session.models()
    assert {:ok, {session, config} = selected, settings} = prepare(offer)
    native = %SpeechToSpeechActivation{system_prompt: "private", tools: []}

    assert {:error, :invalid_configuration} =
             SpeechToSpeechRuntime.provider(selected, settings, native)

    assert {:ok, {^session, public}, private} =
             SpeechToSpeechRuntime.provider(selected, settings, :speech_with_llm)

    assert private[:config] === config
    assert {:ok, descriptor} = session.configure(public)
    assert descriptor.llm_reply?
    refute session.profile().private_notices?
    assert DataRequest.accepts_notices?(offer)
    assert descriptor.output_shape == :continuous
    assert descriptor.output_settlement == :generation_boundary
    assert descriptor.output_timing == :receipt
    assert descriptor.hold == :mute
    assert descriptor.barge_in == :provider

    for id <- ["gemini-live-1", "gpt-live-1"] do
      assert {:ok, other} = Offerings.fetch(entries, :sts, "guest", id)
      assert {:ok, provider, options} = prepare(other)

      assert {:error, :invalid_configuration} =
               SpeechToSpeechRuntime.provider(provider, options, :speech_with_llm)
    end
  end

  test "the test wire only accepts the guest account" do
    assert {:ok, [offer | _]} = AlternateTwoWay.offerings()
    assert {:ok, {session, config}, _} = prepare(offer)
    assert :ok = session.validate(config)

    for wrong <- ["other-key", "direct-key"] do
      assert {:error, :invalid_configuration} = session.validate(%{config | api_key: wrong})
    end
  end

  test "concurrent sibling lookups cannot substitute their host, wire name or settings" do
    assert {:ok, all} = AlternateTwoWay.offerings(:reverse)

    results =
      Task.async_stream(
        all,
        fn offer ->
          assert {:ok, {session, config}, _settings} = prepare(offer)
          assert session == offer.session
          assert {:ok, descriptor} = session.configure(config.public)
          {offer.id, config.wire, descriptor.turn_control}
        end,
        max_concurrency: 4,
        timeout: 5000
      )
      |> Enum.to_list()

    assert results == Enum.map(all, &{:ok, {&1.id, "alternate/" <> &1.id, "provider"}})
  end

  test "simultaneous open sessions can acknowledge and handle input in reverse order without cross-talk" do
    assert {:ok, all} = AlternateTwoWay.offerings()
    running = Enum.map(all, &boot/1)
    running |> Enum.reverse() |> Enum.each(&exercise/1)
  end

  defp boot(offer) do
    options = if external?(offer), do: %{"turn_control" => "external"}, else: %{}
    assert {:ok, selected, settings} = prepare(offer, options)

    {prompt, activation} =
      if offer.protocol == AlternateTwoWay.Reply do
        {nil, :speech_with_llm}
      else
        prompt = "guest prompt " <> offer.id
        {prompt, %SpeechToSpeechActivation{system_prompt: prompt, tools: []}}
      end

    assert {:ok, {session, public}, private} =
             SpeechToSpeechRuntime.provider(selected, settings, activation)

    assert {:ok, descriptor} = session.configure(public)
    assert descriptor.usage_identity.provider == :guest
    check_timing(offer, descriptor)
    assert descriptor.usage_identity.model == offer.id

    assert {:ok, [name: "guest", model: id]} =
             SpeechToSpeechRuntime.usage_identity(session, public)

    assert id == offer.id
    refute inspect({public, private, settings}) =~ "guest-key"

    private = TestCallStartup.sts_transport(private, wire_options: [observer: self()])
    tree = start_supervised!({CapabilityTree, owner: self()}, id: make_ref())

    assert {:ok, allocation, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: session,
               options: public,
               private: private
             )

    assert_receive {:alternate_setup, pid, wire, ^prompt}, 1_000
    assert wire == "alternate/" <> offer.id
    monitor = Process.monitor(pid)
    refute_received {:vxpipe_speech, %Event{session: ^allocation, kind: :ready}}
    {allocation, pid, monitor, wire, offer}
  end

  defp exercise({allocation, pid, monitor, wire, offer}) do
    send(pid, {:accepted, wire})
    assert_receive {:vxpipe_speech, %Event{session: ^allocation, kind: :ready} = ready}, 1_000
    assert :ok = Session.ack(allocation, ready)
    check_opening(offer, allocation, pid)
    context = make_ref()
    activity(offer, allocation, pid, context, :started)
    pcm = for <<value <- offer.id>>, into: <<>>, do: <<value, 0>>
    assert :ok = Session.push_audio(allocation, pcm, response_context: context)
    assert_receive {:alternate_input, ^pid, ^context, ^pcm}, 1_000
    activity(offer, allocation, pid, context, :ended)
    check_notice(offer, allocation, pid, context)
    assert :ok = Session.close(allocation)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 1_000
  end

  defp check_timing(%{protocol: AlternateTwoWay.Delegated}, descriptor) do
    assert descriptor.output_timing == :fragment
    output = %{fragments: [{125, 222, " there"}, {0, 100, "Hello"}]}
    assert OutputTranscript.prefix(output, 100, descriptor.output_timing) == "Hello"
  end

  defp check_timing(offer, descriptor) do
    output = %{
      pending_text: "Hello there",
      word_spans: [{"Hello", 0, 100}, {" there", 125, 222}],
      fragments: []
    }

    expected = if offer.protocol == AlternateTwoWay.Turns, do: "Hello", else: nil
    assert %{output_timing: timing} = descriptor
    assert OutputTranscript.prefix(output, 100, timing) == expected
  end

  defp external?(offer),
    do: offer.protocol == AlternateTwoWay.Turns and offer.variant in [:live_1, :live_3_8]

  defp activity(offer, allocation, pid, context, boundary) do
    result = Session.input_activity(allocation, boundary, response_context: context)

    if external?(offer) do
      assert :ok = result
      assert_receive {:alternate_activity, ^pid, ^context, ^boundary}, 1_000
    else
      assert {:error, :unsupported_operation} = result
      refute_received {:alternate_activity, ^pid, _, _}
    end
  end

  defp check_opening(%{protocol: AlternateTwoWay.Reply}, allocation, pid) do
    origin = make_ref()
    ref = make_ref()

    for action <- [{:speak, ref, "Welcome"}, {:finish, ref}] do
      assert :ok = Session.reply(allocation, action, response_context: origin)
      assert_receive {:alternate_reply, ^pid, ^origin, ^action}, 1_000
    end
  end

  defp check_opening(offer, allocation, pid) do
    origin = make_ref()
    opening = {:fixed, "Welcome " <> offer.id}
    assert :ok = Session.begin_opening(allocation, opening, response_context: origin)
    assert_receive {:alternate_opening, ^pid, ^origin, ^opening}, 1_000
  end

  defp check_notice(%{protocol: protocol}, allocation, pid, context)
       when protocol in [AlternateTwoWay.Continuous, AlternateTwoWay.Reply] do
    assert {:error, :unsupported_operation} =
             Session.platform_event(allocation, :transfer_denied, response_context: context)

    refute_received {:alternate_notice, ^pid, _, _}
  end

  defp check_notice(_, allocation, pid, context) do
    assert :ok = Session.platform_event(allocation, :transfer_denied, response_context: context)
    assert_receive {:alternate_notice, ^pid, ^context, :transfer_denied}, 1_000
  end

  defp selection(id, options, languages) do
    %CapabilitySelection{
      kind: :speech_to_speech,
      provider: "guest",
      model: id,
      options: options,
      languages: languages,
      credential_name: "default",
      provider_options: %{}
    }
  end

  defp prepare(offer), do: prepare(offer, %{})

  defp prepare(offer, options) do
    credentials = %{
      {"tenant", "guest", "default"} => %{"api_key" => "guest-key"},
      {"other", "guest", "default"} => %{"api_key" => "other-key"},
      {"tenant", "fish_audio", "default"} => %{"api_key" => "direct-key"},
      {"tenant", "elevenlabs", "default"} => %{"api_key" => "direct-key"},
      {"tenant", "openai", "default"} => %{"api_key" => "direct-key"},
      {"tenant", "google", "default"} => %{"api_key" => "direct-key"}
    }

    NativeBinding.resolve(offer, selection(offer.id, options, []), "tenant",
      credential_source: {TestTenantCredentialSource, {self(), credentials}}
    )
  end
end
