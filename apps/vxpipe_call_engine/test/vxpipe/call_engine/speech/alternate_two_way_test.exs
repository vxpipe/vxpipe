defmodule Vxpipe.CallEngine.Speech.AlternateTwoWayTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.{Opening, OutputTranscript}
  alias Vxpipe.CallEngine.Flow.{CapabilitySelection, DataRequest}
  alias Vxpipe.CallEngine.PlanStartup.SpeechToSpeechActivation

  alias Vxpipe.CallEngine.Speech.{
    AlternateTwoWay,
    CapabilityTree,
    Event,
    NativeBinding,
    Offering,
    Offerings,
    Session
  }

  alias Vxpipe.CallEngine.{SpeechToSpeechRuntime, TestCallStartup, TestTenantCredentialSource}

  @google [
    {"gemini-live-1", :live_1, AlternateTwoWay.Turns},
    {"gemini-4-live", :live_4, AlternateTwoWay.Turns},
    {"gemini-3.8-live", :live_3_8, AlternateTwoWay.Turns},
    {"gemini-live-duplex-1", :duplex_1, AlternateTwoWay.Continuous}
  ]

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

  for {id, variant, protocol} <- @google do
    @tag id: id, variant: variant, protocol: protocol
    test "#{id} on a different protocol binds its own wire identity and starts under its own credential",
         ctx do
      assert {:ok, all} = AlternateTwoWay.offerings()
      assert {:ok, offer} = Offerings.fetch(all, :sts, "guest", ctx.id)
      assert offer.variant == ctx.variant and offer.protocol == ctx.protocol
      assert {:ok, primary} = Offerings.resolve(:sts, "google", ctx.id)
      assert primary.model == offer.model and primary.variant == offer.variant
      refute primary.protocol == offer.protocol
      assert DataRequest.accepts_notices?(offer) == (ctx.variant != :duplex_1)
      assert DataRequest.accepts_notices?("google", ctx.id) == (ctx.variant != :duplex_1)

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

      assert Opening.audio_only?(opening) == (ctx.variant != :duplex_1)

      assert Opening.audio_only?(%{opening | provider: primary.session}) ==
               (ctx.variant != :duplex_1)

      refute Opening.audio_only?(%{opening | opening_turn: :other})

      offer |> boot() |> exercise()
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
          {offer.id, config.wire, config.public[:turn_control]}
        end,
        max_concurrency: 4,
        timeout: 5000
      )
      |> Enum.to_list()

    assert results == Enum.map(all, &{:ok, {&1.id, "alternate/" <> &1.id, "provider"}})
  end

  test "four open sessions can acknowledge and handle input in reverse order without cross-talk" do
    assert {:ok, all} = AlternateTwoWay.offerings()
    running = Enum.map(all, &boot/1)
    running |> Enum.reverse() |> Enum.each(&exercise/1)
  end

  defp boot(offer) do
    options = if external?(offer), do: %{"turn_control" => "external"}, else: %{}
    assert {:ok, selected, settings} = prepare(offer, options)
    prompt = "guest prompt " <> offer.id
    activation = %SpeechToSpeechActivation{system_prompt: prompt, tools: []}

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

  defp check_timing(offer, descriptor) do
    output = %{
      pending_text: "Hello there",
      word_spans: [{"Hello", 0, 100}, {" there", 125, 222}],
      fragments: []
    }

    expected = if offer.variant == :duplex_1, do: nil, else: "Hello"
    assert %{output_timing: timing} = descriptor
    assert OutputTranscript.prefix(output, 100, timing) == expected
  end

  defp external?(offer), do: offer.variant in [:live_1, :live_3_8]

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

  defp check_opening(offer, allocation, pid) do
    origin = make_ref()
    opening = {:fixed, "Welcome " <> offer.id}
    assert :ok = Session.begin_opening(allocation, opening, response_context: origin)
    assert_receive {:alternate_opening, ^pid, ^origin, ^opening}, 1_000
  end

  defp check_notice(%{protocol: AlternateTwoWay.Continuous}, allocation, pid, context) do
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
      {"tenant", "google", "default"} => %{"api_key" => "direct-key"}
    }

    NativeBinding.resolve(offer, selection(offer.id, options, []), "tenant",
      credential_source: {TestTenantCredentialSource, {self(), credentials}}
    )
  end
end
