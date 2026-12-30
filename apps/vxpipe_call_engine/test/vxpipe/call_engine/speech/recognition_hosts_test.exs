defmodule Vxpipe.CallEngine.Speech.RecognitionHostsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  alias Vxpipe.CallEngine.Speech.{
    AlternateRecognition,
    CapabilityTree,
    NativeBinding,
    Offering,
    Offerings,
    Session
  }

  alias Vxpipe.CallEngine.{SpeechToTextRuntime, TestTenantCredentialSource}
  alias Vxpipe.Providers.Registry

  @external_resource Path.expand("../../../fixtures/speech/installed.json", __DIR__)

  # CompatibleSTT and SegmentSTT exercise both Flux models separately.
  @native for row <- @external_resource |> File.read!() |> JSON.decode!(),
              row["capability"] == "stt" and row["provider"] != "deepgram",
              do: {row["provider"], row["model"]}

  test "the private catalog stays outside discovery and serves every native model in either order" do
    refute Map.has_key?(Registry.catalog(), "alternate")
    assert {:ok, direct} = AlternateRecognition.offerings()
    assert length(direct) == length(@native)
    assert {:ok, reversed} = AlternateRecognition.offerings(:reverse)
    assert reversed == Enum.reverse(direct)
    assert Enum.map(Enum.filter(reversed, & &1.default), & &1.id) == ["automatic"]

    for order <- [direct, reversed] do
      got =
        order
        |> Task.async_stream(
          fn offer ->
            assert {:ok, {AlternateRecognition, public}, private} = prepare(offer)
            assert private[:speech_binding].offer == offer
            assert {:ok, descriptor} = AlternateRecognition.configure(public)
            identity = descriptor.usage_identity
            assert identity.provider == :alternate
            identity.model
          end,
          max_concurrency: 4,
          timeout: 5000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert got == Enum.map(order, & &1.id)
    end
  end

  test "a second host can keep a model-specific Morse timing and narrow its sample rates" do
    assert {:ok, catalog} = AlternateRecognition.offerings()
    assert {:ok, guest} = Offerings.fetch(catalog, :stt, "alternate", "alt-morse")
    assert {:error, _} = prepare(guest, %{options: %{"sample_rate" => 48_000}})
    refute_received {:tenant_credential_resolved, _, _, _}

    assert {:ok, {AlternateRecognition, public}, private} =
             prepare(guest, %{options: %{"unit_duration_ms" => 80}})

    assert public[:unit_duration_ms] == 80
    assert private[:speech_binding].descriptor.settings.config.unit_duration_ms == 80
  end

  for {provider, id} <- @native do
    test "#{provider} #{id} can run under a separate authenticated host" do
      provider = unquote(provider)
      id = unquote(id)
      assert {:ok, original} = Offerings.resolve(:stt, provider, id)
      assert {:ok, catalog} = AlternateRecognition.offerings()
      remote_id = if id == "stt-rt-v6", do: "automatic", else: "alt-" <> id
      assert {:ok, other} = Offerings.fetch(catalog, :stt, "alternate", remote_id)
      assert other.model == original.model and other.variant == original.variant
      refute other.protocol == original.protocol
      assert {:error, _} = Offerings.resolve(:stt, "alternate", remote_id)
      assert {:error, _} = prepare(other, %{vad: true})
      assert {:error, _} = prepare(other, %{languages: ["en"]})
      assert {:error, _} = prepare(other, %{options: %{"unknown" => true}})
      refute_received {:tenant_credential_resolved, _, _, _}

      preferences = ["es", "en", "en-US"]
      hints = Offering.hints(original, preferences)
      assert [] = Offering.hints(other, preferences)
      refute_received {:native_connected, _, _, _}

      assert {:ok, {AlternateRecognition, public}, private} = prepare(other)
      tree = start_supervised!({CapabilityTree, owner: self()})

      assert {:ok, session, :starting} =
               Session.start(CapabilityTree.scope(tree),
                 provider: AlternateRecognition,
                 options: public,
                 private: private
               )

      assert_receive {:native_connected, peer, worker, "example.invalid"}, 1_000
      assert_receive {:guest_credential_matched, ^peer}

      assert_receive {:native_sent, ^peer,
                      {:configure, %{"recognizer" => upstream, "settings" => settings}}}

      assert settings == Map.new(public)
      refute Map.has_key?(settings, :api_key)
      assert upstream == if(id == "stt-rt-v6", do: "alt/v6", else: "private/" <> id)
      assert_receive {:vxpipe_speech, %{kind: :ready, session: ^session} = ready}
      assert :ok = Session.ack(session, ready)
      first = turn(session, worker, peer, upstream, "HI")
      second = turn(session, worker, peer, upstream, "OK")
      assert first != second
      ref = Process.monitor(peer)
      assert :ok = Session.close(session)
      assert_receive {:DOWN, ^ref, :process, ^peer, _}
      assert {:ok, ^original} = Offerings.resolve(:stt, provider, id)
      assert hints == Offering.hints(original, preferences)
    end
  end

  defp turn(session, worker, peer, upstream, text) do
    assert :ok = Session.push_audio(session, <<0, 0>>)
    assert_receive {:native_sent, ^peer, {:audio, <<0, 0>>}}
    send(worker, {:host_final, peer, upstream, text})

    assert_receive {:vxpipe_speech,
                    %{kind: :speech_started, session: ^session, turn_ref: turn} = started},
                   1_000

    assert :ok = Session.ack(session, started)

    assert_receive {:vxpipe_speech,
                    %{kind: :turn_ended, session: ^session, turn_ref: ^turn, text: ^text} = final},
                   1_000

    assert :ok = Session.ack(session, final)
    turn
  end

  defp selection(offer),
    do: %CapabilitySelection{
      provider: "alternate",
      model: offer.id,
      kind: :speech_to_text,
      credential_name: "default",
      options: %{},
      provider_options: %{}
    }

  defp prepare(offer, overrides_for_selection \\ %{}) do
    selected = Map.merge(selection(offer), overrides_for_selection)
    key = "test-host-" <> offer.id
    credentials = %{{"one", "alternate", "default"} => %{"api_key" => key}}

    overrides = [
      credential_source: {TestTenantCredentialSource, {self(), credentials}},
      speech_to_text: [
        providers: %{
          AlternateRecognition => [wire_options: [observer: self(), expected_token: key]]
        }
      ]
    ]

    with {:ok, selected, settings} <-
           NativeBinding.resolve(offer, selected, "one", overrides),
         do: SpeechToTextRuntime.provider(selected, settings)
  end
end
