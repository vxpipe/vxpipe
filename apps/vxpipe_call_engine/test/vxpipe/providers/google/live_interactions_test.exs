defmodule Vxpipe.Providers.Google.LiveInteractionsTest do
  use ExUnit.Case, async: true
  alias Vxpipe.Providers.Google.{Duplex, LiveInteractions, LiveTranscripts}
  @model "gemini-live-duplex-1"

  test "Duplex uses private, direct Live Interactions creation and attaches by ID" do
    tool = %{
      "name" => "find_item",
      "description" => "Find item",
      "parametersJsonSchema" => %{"type" => "object", "properties" => %{}}
    }

    assert {:ok, config} =
             Duplex.new(
               api_key: "test-key",
               model: @model,
               system_prompt: "Help",
               tools: [tool],
               opening: {:fixed, "Welcome."}
             )

    assert config.url == "wss://generativelanguage.googleapis.com/v1beta/interactions/live"
    assert config.headers == [{"x-goog-api-key", "test-key"}]
    refute inspect(config) =~ "test-key"

    assert %{
             "event_type" => "interaction.create",
             "model" => @model,
             "store" => false,
             "system_instruction" => prompt,
             "tools" => [
               %{
                 "type" => "function",
                 "name" => "find_item",
                 "parameters" => %{"type" => "object"}
               }
             ],
             "generation_config" => %{
               "speech_config" => [%{"voice" => "Fola", "language" => "en-US"}],
               "audio_config" => %{"input_stream" => "audio/pcm;rate=16000"}
             }
           } = JSON.decode!(LiveInteractions.start(config, nil))

    assert String.ends_with?(prompt, "\nWelcome.")

    assert JSON.decode!(LiveInteractions.start(config, "session")) == %{
             "event_type" => "interaction.connect",
             "id" => "session"
           }

    assert JSON.decode!(LiveInteractions.complete()) == %{"event_type" => "interaction.complete"}

    for invalid <- [
          [turn_control: "external"],
          [voice: "voice_private"],
          [language: "zz"],
          [model: "gemini-live-1"],
          [endpoint: "custom"],
          [opening: {:fixed, ""}]
        ] do
      assert {:error, :invalid_configuration} = Duplex.new([api_key: "key"] ++ invalid)
    end
  end

  test "Duplex explicitly invites speech on silence only for an opening" do
    for opening <- [:generated, {:fixed, "Welcome."}, nil] do
      {:ok, config} = Duplex.new(api_key: "test-key", system_prompt: "Help.", opening: opening)
      %{"system_instruction" => prompt} = JSON.decode!(LiveInteractions.start(config, nil))

      if opening do
        assert String.starts_with?(prompt, "Speak first as soon as the session starts")
        assert prompt =~ "even if the caller is silent"
        assert prompt =~ "\n\nHelp.\n\nThe call is connected. Greet the user now"
      else
        refute prompt =~ "Speak first"
        assert prompt =~ "Wait for the caller"
      end
    end
  end

  test "audio and one tool result use their own JSON events" do
    assert %{"event_type" => "input.audio.append", "data" => "AQI="} =
             JSON.decode!(LiveInteractions.audio(<<1, 2>>))

    assert {:ok, encoded} = LiveInteractions.result("a", "find_item", %{"count" => 1})

    assert JSON.decode!(encoded) == %{
             "event_type" => "function_result",
             "call_id" => "a",
             "name" => "find_item",
             "is_error" => false,
             "result" => %{"count" => 1}
           }

    assert {:error, _} =
             LiveInteractions.result("a", "find_item", %{"x" => String.duplicate("x", 280_000)})

    assert {:ok, {:audio, <<1, 2>>}} = decode("output.audio.append", %{"data" => "AQI="})
    assert {:error, :invalid_event} = decode("output.audio.append", %{"data" => "AQ=="})
    assert {:error, :provider_failed} = decode("error", %{"error" => %{"message" => "secret"}})
    assert {:ok, :ignore} = decode("step.delta", %{"text" => "private"})
    assert {:ok, {:created, "abc"}} = decode("interaction.created", %{"interaction_id" => "abc"})
    assert {:ok, :attached} = decode("interaction.connected", %{})
    assert {:error, :invalid_tool_result} = LiveInteractions.result("a", "find_item", "private")

    assert {:ok, {:completed, %{}}} =
             decode("interaction.status_update", %{"status" => "completed", "usage" => %{}})

    assert {:ok, :rotate} = decode("interaction.requires_reconnection", %{})
    assert {:error, :invalid_event} = decode("interaction.created", %{})
  end

  test "overlapping user and model transcripts commit only final deltas once" do
    tracks = LiveTranscripts.new()
    assert {:ok, tracks, :pending} = update(tracks, "start", "a", %{"source" => "model"})
    assert {:ok, tracks, :pending} = update(tracks, "start", "b", %{"source" => "user"})

    assert {:ok, tracks, :pending} =
             update(tracks, "delta", "b", %{"transcription_type" => "interim", "text" => "wrong"})

    assert {:ok, tracks, :pending} =
             update(tracks, "delta", "a", %{"transcription_type" => "final", "text" => "Hi"})

    assert {:ok, tracks, :pending} =
             update(tracks, "delta", "b", %{"transcription_type" => "final", "text" => "Wait"})

    assert {:ok, tracks, {:user, "Wait", _, _}} = update(tracks, "stop", "b", %{})
    assert {:ok, tracks, {:model, "Hi", _, _}} = update(tracks, "stop", "a", %{})
    assert {:ok, ^tracks, :pending} = update(tracks, "stop", "a", %{})
    assert {:ok, tracks, :pending} = update(tracks, "start", "c", %{"source" => "model"})

    assert {:error, :invalid_transcript} =
             update(tracks, "delta", "c", %{
               "source" => "user",
               "transcription_type" => "final",
               "text" => "crossed"
             })

    assert {:ok, _, :pending} = update(tracks, "stop", "c", %{})
  end

  test "two model streams cannot interleave their words on a shared audio burst" do
    {:ok, tracks, :pending} = update(LiveTranscripts.new(), "start", "a", %{"source" => "model"})

    {:ok, tracks, :pending} =
      update(tracks, "delta", "a", %{"transcription_type" => "final", "text" => "Clo"})

    {tracks, %{text: "Clo"}} = LiveTranscripts.take_model(tracks, true)
    assert {:error, :invalid_transcript} = update(tracks, "start", "b", %{"source" => "model"})
  end

  test "moving final deltas into audio does not reset a transcript's size limit" do
    {:ok, tracks, :pending} = update(LiveTranscripts.new(), "start", "a", %{"source" => "model"})
    payload = %{"transcription_type" => "final", "text" => String.duplicate("x", 65_536)}
    assert {:ok, tracks, :pending} = update(tracks, "delta", "a", payload)
    {tracks, %{text: _}} = LiveTranscripts.take_model(tracks, true)

    assert {:error, :invalid_transcript} =
             update(tracks, "delta", "a", %{payload | "text" => "x"})
  end

  defp decode(type, fields),
    do: LiveInteractions.decode(JSON.encode!(Map.put(fields, "event_type", type)))

  defp update(tracks, op, id, fields) do
    {:ok, {:transcript, event}} =
      decode("output.transcript." <> op, Map.put(fields, "transcript_id", id))

    LiveTranscripts.update(tracks, event, 100)
  end
end
