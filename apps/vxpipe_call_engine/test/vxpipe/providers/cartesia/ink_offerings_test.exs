defmodule Vxpipe.Providers.Cartesia.InkOfferingsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution

  alias Vxpipe.CallEngine.Speech.{
    CapabilityTree,
    ConversationLanguages,
    Models,
    Offering,
    Offerings,
    Session
  }

  alias Vxpipe.CallEngine.{SpeechToTextRuntime, TestTenantCredentialSource}
  alias Vxpipe.CallEngine.TestCartesiaSTTTransport, as: Wire
  alias Vxpipe.Providers.Cartesia.{STT, STTSession}

  @preview "ink-preview"
  @current "ink-2"
  @prefs ~w(en fr hi ja es de it)
  @allowed ~w(en fr hi ja es de)

  test "only Preview accepts ordered hints, with no sibling or call preference leakage" do
    assert {:ok, current} = Offerings.resolve(:stt, "cartesia", @current)
    assert {:ok, preview} = Offerings.resolve(:stt, "cartesia", @preview)
    assert current.model == Models.Ink and preview.model == Models.Ink
    assert current.variant != preview.variant
    assert current.default and not preview.default

    assert Offering.languages(current) == %{
             default: "automatic",
             multiple: false,
             values: [],
             detected: ~w(en fr hi ja es)
           }

    assert Offering.languages(preview).max_hints == 6

    for ids <- [[@current, @preview], [@preview, @current]] do
      expected = for id <- ids, do: {id, if(id == @current, do: [], else: @allowed)}
      assert Enum.map(ids, &resolve/1) == expected

      results =
        ids
        |> Task.async_stream(&resolve/1, timeout: 5000)
        |> Enum.map(fn {:ok, result} -> result end)

      assert results == expected
    end

    for {id, hints} <- [
          {@current, ["en"]},
          {@preview, ["en", "en"]},
          {@preview, @prefs},
          {"ink-next", []}
        ] do
      assert {:error, _} = select(id, hints)
      assert {:error, _} = STT.public_options(model: id, languages: hints)
    end

    refute_received {:cartesia_stt_started, _, _}
  end

  for {id, hints} <- [{@current, []}, {@preview, []}, {@preview, ["fr"]}, {@preview, @allowed}] do
    test "#{id} prepares and runs with #{length(hints)} hints" do
      id = unquote(id)
      hints = unquote(hints)
      assert {:ok, selection} = select(id, hints)
      entries = %{{"one", "cartesia", "default"} => %{"api_key" => "offline"}}
      wire = [wire_module: Wire, wire_options: [observer: self()]]

      options = [
        credential_source: {TestTenantCredentialSource, {self(), entries}},
        speech_to_text: [providers: %{STTSession => wire}]
      ]

      assert {:ok, prepared, settings} =
               SpeechProviderResolution.resolve_provider(
                 selection,
                 "one",
                 options,
                 :speech_to_text
               )

      assert {:ok, {STTSession, public}, private} =
               SpeechToTextRuntime.provider(prepared, settings)

      assert Keyword.has_key?(private, :speech_binding)
      {session_module, config} = prepared
      swapped = %{config | model: if(id == @current, do: @preview, else: @current)}

      assert {:error, :invalid_configuration} =
               SpeechToTextRuntime.provider({session_module, swapped}, settings)

      refute_received {:cartesia_stt_started, _, _}
      tree = start_supervised!({CapabilityTree, owner: self()})

      assert {:ok, session, :starting} =
               Session.start(CapabilityTree.scope(tree),
                 provider: STTSession,
                 options: public,
                 private: private
               )

      assert_receive {:cartesia_stt_started, peer, connection}, 1000

      query =
        connection.url
        |> URI.parse()
        |> Map.fetch!(:query)
        |> URI.query_decoder()
        |> Enum.to_list()

      assert query ==
               [{"model", id}, {"encoding", "pcm_s16le"}, {"sample_rate", "16000"}] ++
                 Enum.map(hints, &{"language_hint", &1})

      assert :ok = Wire.deliver(peer, %{type: "connected", request_id: "one"})

      assert_receive {:vxpipe_speech,
                      %{session: ^session, kind: :ready, provider_request_id: "one"} = ready}

      assert :ok = Session.ack(session, ready)
      assert {:ok, descriptor} = Session.describe(session)
      assert descriptor.usage_identity.model == id
      assert descriptor.eager_end? and descriptor.resume? and descriptor.finite_input?
      assert :ok = Session.push_audio(session, <<1, 0>>)
      assert_receive {:cartesia_stt_audio, ^peer, <<1, 0>>}
      assert :ok = Session.close(session)
    end
  end

  defp select(id, hints),
    do:
      CapabilitySelection.new(
        %{provider: "cartesia", model: id, languages: hints},
        :speech_to_text,
        []
      )

  defp resolve(id), do: {id, ConversationLanguages.resolve(@prefs, :stt, "cartesia", id)}
end
