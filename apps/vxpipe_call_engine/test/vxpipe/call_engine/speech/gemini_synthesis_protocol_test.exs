defmodule Vxpipe.CallEngine.Speech.GeminiSynthesisProtocolTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{GeminiSynthesisContract, HTTPSynthesisContract}
  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, Offerings, Session}
  alias Vxpipe.CallEngine.TestTTSHTTPServer, as: Server

  @model "gemini-3.1-flash-tts-preview"
  @hosted "google/" <> @model
  @google "google"
  @zenmux "zenmux"
  @pcm <<1, 0, 2, 0>>

  for {host, model, other} <- [
        {@google, "gemini-3.8-flash-tts", @zenmux},
        {@google, "gemini-3.8-flash-lite-tts", @zenmux},
        {@google, @model, @zenmux},
        {@zenmux, @hosted, @google}
      ] do
    describe "#{host} #{model} event stream" do
      @describetag host: host, model: model, other: other

      test "streams progressively, reuses the idle connection and discards an interrupted response",
           ctx do
        chunks = HTTPSynthesisContract.chunks(&delta(ctx.host, &1), done(ctx.host))
        server = server(ctx.host, chunks)
        session = start(ctx, server)
        HTTPSynthesisContract.check(session, server, ctx.model)
      end

      test "authenticates only for the chosen host and credits audio for that request", ctx do
        session = start(ctx, fragmented_server(ctx.host, ctx.host))
        assert {:ok, %{ref: request} = handle} = Session.speak(session, "Hello")
        assert %Event{request_ref: ^request} = event(session, :input_submitted)
        assert_request(ctx)

        assert_receive {:vxpipe_speech_audio,
                        %Audio{request_ref: ^request, payload: @pcm} = audio},
                       2_000

        assert audio.usage.generated_bytes == 4
        assert audio.usage.usage_identity.model == ctx.model
        assert Atom.to_string(audio.usage.usage_identity.provider) == ctx.host
        assert :ok = Session.validate_audio(session, audio)
        assert :ok = Session.ack_audio(session, audio)
        assert %Event{request_ref: ^request} = event(session, :completed)
        refute_received {:vxpipe_tts_timing, ^session, _, _}
        assert :ok = Session.settle_output(session, handle, 1)
        assert :ok = Session.close(session)
      end

      test "after cancellation the next utterance owns only its own audio and usage", ctx do
        assert {:ok, offer} = Offerings.resolve(:tts, ctx.host, ctx.model)

        assert {:ok, config} =
                 offer.protocol.new(
                   api_key: "offline-" <> ctx.host,
                   model: ctx.model,
                   voice: "Puck"
                 )

        config = %{config | endpoint: endpoint(config, fragmented_server(ctx.host, ctx.host))}

        usage =
          GeminiSynthesisContract.check(offer.provider, ctx.model, offer.session, config)

        assert usage.generated_bytes == byte_size(@pcm)
        assert usage.usage_identity.provider == offer.provider
        assert usage.usage_identity.model == ctx.model

        for phrase <- [
              "This phrase will be interrupted after its first audio chunk.",
              "Hola, buenos días."
            ] do
          assert_received {:tts_http_request, _, _, :matched, body}
          assert body["model"] == ctx.model
          assert body["input"] == phrase
        end

        refute_received {:tts_http_request, _, _, _, _}
      end

      @tag :integration
      test "a quota rejection cannot play audio or trigger another POST", ctx do
        # A well-formed audio stream must still be rejected on a failed HTTP response.
        chunks = [delta(ctx.host, @pcm), done(ctx.host)]
        session = start(ctx, server(ctx.host, chunks, 429))
        assert {:ok, %{ref: request}} = Session.speak(session, "Hello")
        assert %Event{request_ref: ^request} = event(session, :input_submitted)
        assert_request(ctx)
        assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 2_000
        refute_received {:tts_http_request, _, _, _, _}
        refute_received {:vxpipe_speech_audio, %Audio{request_ref: ^request}}
        refute_received {:vxpipe_speech, %Event{request_ref: ^request, kind: :completed}}
      end

      test "the sibling response cannot generate audio or signal completion", ctx do
        session = start(ctx, fragmented_server(ctx.host, ctx.other))
        assert {:ok, %{ref: request}} = Session.speak(session, "Hello")
        assert %Event{request_ref: ^request} = event(session, :input_submitted)
        assert_request(ctx)
        assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 2_000
        refute_received {:vxpipe_speech_audio, %Audio{request_ref: ^request}}
        refute_received {:vxpipe_speech, %Event{request_ref: ^request, kind: :completed}}
      end
    end
  end

  defp start(ctx, server) do
    assert {:ok, offer} = Offerings.resolve(:tts, ctx.host, ctx.model)

    options =
      [model: ctx.model, voice: "Kore"] ++
        if(ctx.host == @google, do: [language: "en-US"], else: [])

    assert {:ok, config} = offer.protocol.new([api_key: "offline-" <> ctx.host] ++ options)
    endpoint = endpoint(config, server)

    tree = start_supervised!({CapabilityTree, owner: self()})

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: offer.session,
               options: options,
               private: [config: %{config | endpoint: endpoint}],
               usage: true
             )

    assert %Event{readiness: :initialized} = event(session, :ready)
    session
  end

  defp server(host, chunks, status \\ 200) do
    start_supervised!(
      {Server,
       owner: self(),
       status: status,
       chunks: chunks,
       type: "text/event-stream",
       check_headers: headers(host)}
    )
  end

  defp fragmented_server(host, response) do
    {one, two} = :erlang.split_binary(delta(response, @pcm) <> done(response), 13)
    server(host, [one, two])
  end

  defp endpoint(config, server) do
    Server.endpoint(server) |> URI.merge(URI.parse(config.endpoint).path) |> URI.to_string()
  end

  defp headers(@google),
    do: %{
      "authorization" => [],
      "x-goog-api-key" => ["offline-google"],
      "api-revision" => ["2026-05-20"],
      "accept" => ["text/event-stream"]
    }

  defp headers(@zenmux),
    do: %{
      "authorization" => ["Bearer offline-zenmux"],
      "x-goog-api-key" => [],
      "api-revision" => [],
      "accept" => ["text/event-stream"]
    }

  defp assert_request(%{host: @google, model: model}) do
    assert_receive {:tts_http_request, _, "/v1beta/interactions", :matched, body}, 2_000

    assert body == %{
             "model" => model,
             "input" => "Hello",
             "stream" => true,
             "response_format" => %{"type" => "audio"},
             "generation_config" => %{
               "speech_config" => [%{"voice" => "Kore", "language" => "en-US"}]
             }
           }
  end

  defp assert_request(%{host: @zenmux}) do
    assert_receive {:tts_http_request, _, "/api/v1/audio/speech", :matched, body}, 2_000

    assert body == %{
             "model" => @hosted,
             "input" => "Hello",
             "stream" => true,
             "voice" => "Kore",
             "response_format" => "pcm"
           }
  end

  defp delta(@google, pcm),
    do:
      frame(%{
        event_type: "step.delta",
        delta: %{type: "audio", data: Base.encode64(pcm), mime_type: "audio/l16"}
      })

  defp delta(@zenmux, pcm),
    do:
      frame(%{
        type: "speech.audio.delta",
        audio: Base.encode64(pcm),
        mime_type: "audio/L16;rate=24000"
      })

  defp done(@google),
    do: frame(%{event_type: "interaction.completed", interaction: %{status: "completed"}})

  defp done(@zenmux), do: frame(%{type: "speech.audio.done"}) <> "data: [DONE]\n\n"
  defp frame(item), do: "data: " <> JSON.encode!(item) <> "\n\n"

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 2_000
    assert :ok = Session.ack(session, event)
    event
  end
end
