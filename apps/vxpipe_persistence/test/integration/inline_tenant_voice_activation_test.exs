defmodule Vxpipe.Persistence.Integration.InlineTenantVoiceActivationTest do
  use Vxpipe.Persistence.DataCase, async: false

  import Ecto.Query
  import Vxpipe.Persistence.TestTenantVoiceFixture, only: [source: 0]

  alias Vxpipe.CallEngine.TestCallStartup
  alias Vxpipe.Calls
  alias Vxpipe.Calls.ProviderCredentials
  alias Vxpipe.Persistence.TestTenantVoiceFixture

  @moduletag :integration
  @moduletag timeout: 20_000

  setup do
    TestTenantVoiceFixture.new()
  end

  test "runs a synthetic Google and Deepgram voice turn from the persisted tenant plan", ctx do
    configure_voice_transports()
    assert {:ok, draft} = Calls.save_flow(ctx.tenant.key, source(), ctx.options)

    assert {:ok, published} =
             Calls.publish_flow(ctx.tenant.key, draft.flow_id, 1, ctx.options)

    assert [route] = published.routes
    assert {:ok, prepared, token} = Calls.prepare_call(ctx.principal, route.key, %{}, ctx.options)

    assert {:ok, claim} =
             Calls.claim_join_token(
               token.secret,
               %{tenant_key: ctx.tenant.key, call_id: prepared.id, participant_key: route.key},
               ctx.options
             )

    plan = claim.call.plan

    assert {:ok, room} =
             TestCallStartup.start_call(plan,
               credential_source: {Vxpipe.Calls.ProviderCredentialSource, ctx.options}
             )

    sink = start_supervised!({Vxpipe.CallEngine.TestAudioOutputSink, observer: self()})

    assert {:ok, _attachment} =
             TestCallStartup.attach_caller(plan, room, sink,
               connection_id: "inline-voice-connection"
             )

    TestCallStartup.await_ready(plan.room_id, sink)
    assert_receive {:test_tts_transport_started, tts, tts_connection}, 2_000
    assert tts_connection.headers == [{"Authorization", "Token deepgram-inline-private-marker"}]

    assert_receive {:test_stt_transport_started, stt, stt_connection}, 2_000
    assert stt_connection.headers == [{"Authorization", "Token deepgram-inline-private-marker"}]

    Vxpipe.CallEngine.TestSpeechToTextTransport.deliver(stt, speech_message("StartOfTurn", 1))
    Vxpipe.CallEngine.TestSpeechToTextTransport.deliver(stt, speech_message("EndOfTurn", 2))
    assert_receive {:tenant_google_request, request}, 5_000
    assert request.scheme == :https
    assert request.host == "generativelanguage.googleapis.com"
    assert {"x-goog-api-key", "google-inline-private-marker"} in request.headers
    refute request.query =~ "inline-private-marker"
    assert_receive {:test_tts_control, ^tts, speak}, 5_000
    assert JSON.decode!(speak) == %{"type" => "Speak", "text" => "Hello back."}
    assert_receive {:test_tts_control, ^tts, flush}, 2_000
    assert JSON.decode!(flush) == %{"type" => "Flush"}

    Vxpipe.CallEngine.TestTextToSpeechTransport.deliver_control(
      tts,
      ~s({"type":"SpeechStarted","request_id":"fixture-ready","speech_id":"voice"})
    )

    # One 20 ms frame from the 48 kHz voice becomes 320 samples in the 16 kHz room.
    pcm = for sample <- 0..959, into: <<>>, do: <<sample::little-signed-16>>
    Vxpipe.CallEngine.TestTextToSpeechTransport.deliver_audio(tts, pcm)

    assert_receive {:test_audio_output, ^sink,
                    %{audio_scope: :conversation, correlation_id: spoken, sample_rate: 16_000} =
                      frame},
                   2_000

    expected = for sample <- 0..959//3, into: <<>>, do: <<sample::little-signed-16>>
    assert frame.payload == expected

    Vxpipe.CallEngine.TestTextToSpeechTransport.deliver_control(
      tts,
      ~s({"type":"SpeechMetadata","request_id":"fixture-ready","speech_id":"voice"})
    )

    assert_receive {:test_audio_output_finish, ^sink, ^spoken}, 2_000
    :ok = Vxpipe.CallEngine.TestAudioOutputSink.playback_started(sink)
    :ok = Vxpipe.CallEngine.TestAudioOutputSink.playback_progress(sink, 20, 20)
    :ok = Vxpipe.CallEngine.TestAudioOutputSink.playback_completed(sink)
  end

  test "revoked recognition cannot fall back to the active synthesis credential on attach", ctx do
    configure_voice_transports()

    assert {:ok, recognition} =
             ProviderCredentials.provision(
               ctx.tenant.key,
               "deepgram",
               "recognition",
               "api_key",
               %{"api_key" => "recognition-private-marker"},
               ctx.options
             )

    flow =
      put_in(
        source(),
        [:defaults, :capabilities, :speech_to_text, :credential_name],
        "recognition"
      )

    assert {:ok, draft} = Calls.save_flow(ctx.tenant.key, flow, ctx.options)

    assert {:ok, published} =
             Calls.publish_flow(ctx.tenant.key, draft.flow_id, 1, ctx.options)

    assert [route] = published.routes

    assert {:ok, prepared, _token} =
             Calls.prepare_call(ctx.principal, route.key, %{}, ctx.options)

    plan = prepared.plan
    assert plan.credential_bindings[{"deepgram", "recognition"}]["id"] == recognition.id

    assert {:ok, room} =
             TestCallStartup.start_call(plan,
               credential_source: {Vxpipe.Calls.ProviderCredentialSource, ctx.options}
             )

    assert {1, _} =
             Repo.update_all(
               from(c in Vxpipe.Persistence.Schema.ProviderCredential,
                 where: c.public_id == ^recognition.id
               ),
               set: [status: "revoked"]
             )

    assert {:error, :provider_credential_revoked} =
             ProviderCredentials.resolve(ctx.tenant.key, "deepgram", "recognition", ctx.options)

    assert {:ok, _} =
             ProviderCredentials.resolve(ctx.tenant.key, "deepgram", "default", ctx.options)

    sink = start_supervised!({Vxpipe.CallEngine.TestAudioOutputSink, observer: self()})

    assert {:error, %{code: :speech_to_text_unavailable}} =
             TestCallStartup.attach_caller(plan, room, sink,
               connection_id: "revoked-inline-connection"
             )

    refute_receive {:test_stt_transport_started, _, _}
    refute_receive {:test_tts_transport_started, _, _}
  end

  defp configure_voice_transports do
    {:ok, options} =
      Vxpipe.AgentRuntime.ProviderSelection.translate(
        "google",
        "gemini-3.5-flash-lite",
        %{},
        %{}
      )

    assert Keyword.fetch!(options, :streaming),
           "the synthetic request adapter requires the streaming provider path"

    settings = Application.fetch_env!(:vxpipe_call_engine, Vxpipe.CallEngine.Application)
    previous_adapter = Application.fetch_env(:req_llm, :finch_request_adapter)
    previous_google = Application.fetch_env(:req_llm, :google)
    previous_target = Application.fetch_env(:vxpipe_persistence, :tenant_google_stream)
    server = start_supervised!(Vxpipe.Persistence.TestTenantGoogleStream)
    port = Vxpipe.Persistence.TestTenantGoogleStream.port(server)

    Application.put_env(
      :req_llm,
      :finch_request_adapter,
      Vxpipe.Persistence.TestTenantGoogleStream
    )

    Application.put_env(:req_llm, :google,
      base_url: "https://retired-endpoint.example.test",
      api_key: "retired-private-marker"
    )

    Application.put_env(:vxpipe_persistence, :tenant_google_stream, {self(), port})

    Application.put_env(
      :vxpipe_call_engine,
      Vxpipe.CallEngine.Application,
      settings
      |> Keyword.update!(:room_mixer, &Keyword.merge(&1, sample_rate: 16_000, frame_samples: 320))
      |> Keyword.put(:speech_to_text,
        providers: %{
          Vxpipe.Providers.Deepgram.STTSession => [
            enabled: true,
            wire_module: Vxpipe.CallEngine.TestSpeechToTextTransport,
            wire_options: [observer: self(), ready_on_start: true],
            media_ingress: [
              maximum_frames: 50,
              maximum_bytes: 262_144,
              maximum_age_ms: 2_000,
              maximum_consecutive_overflows: 5
            ]
          ]
        }
      )
      |> Keyword.put(:text_to_speech,
        providers: %{
          Vxpipe.Providers.Deepgram.TTSSession => [
            enabled: true,
            wire_module: Vxpipe.CallEngine.TestTextToSpeechTransport,
            wire_options: [observer: self(), ready_on_start: true],
            maximum_requests: 4
          ]
        }
      )
    )

    on_exit(fn ->
      Application.put_env(:vxpipe_call_engine, Vxpipe.CallEngine.Application, settings)

      for {app, key, value} <- [
            {:req_llm, :finch_request_adapter, previous_adapter},
            {:req_llm, :google, previous_google},
            {:vxpipe_persistence, :tenant_google_stream, previous_target}
          ] do
        case value do
          {:ok, previous} -> Application.put_env(app, key, previous)
          :error -> Application.delete_env(app, key)
        end
      end
    end)
  end

  defp speech_message(event, sequence) do
    JSON.encode!(%{
      "type" => "TurnInfo",
      "request_id" => "fixture-ready",
      "sequence_id" => sequence,
      "event" => event,
      "turn_index" => 0,
      "audio_window_start" => 0.0,
      "audio_window_end" => 1.0,
      "transcript" => "Hello there",
      "words" => [],
      "end_of_turn_confidence" => 0.8,
      "trigger" => "model"
    })
  end
end
