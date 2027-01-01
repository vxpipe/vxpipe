defmodule Vxpipe.CallEngine.Integration.MistralAgentFlushTest do
  use ExUnit.Case, async: false
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, ClipStreamSupervisor, Event, Session}
  alias Vxpipe.Providers.Deepgram.LiveFixture
  alias Vxpipe.Providers.Mistral.{AgentStream, STT, STTSession}

  @moduletag :live_providers
  @moduletag :live_mistral
  @moduletag :capture_log

  @moduletag timeout: 30_000
  @tag :live_mistral_agent_flush
  test "a single Voxtral 3.1 socket returns two independent played ranges without VAD" do
    # Both samples already exist locally. Two paced phrases, one session each, no retry loop.
    first = File.read!(LiveFixture.pcm_path())
    second = File.read!(LiveFixture.short_pcm_path())
    {:ok, config} = STT.new(api_key: System.fetch_env!("MISTRAL_API_KEY"), language: "en")
    stream = CapabilityTree.address({self(), :mistral_agent})
    start_supervised!({ClipStreamSupervisor, module: AgentStream, name: stream})
    tree = start_supervised!({CapabilityTree, owner: self()})
    private = [config: config, agent_stream: stream]
    scope = CapabilityTree.scope(tree)
    assert config.model == "voxtral-mini-transcribe-realtime-3-1"
    {wire, first_words} = recognize(scope, private, first)
    assert first_words == ~w(the final word is telescope)
    assert {^wire, ["yes"]} = recognize(scope, private, second)
  end

  defp recognize(scope, private, pcm) do
    config = Keyword.fetch!(private, :config)
    deadline = System.monotonic_time(:millisecond) + 10_000

    assert {:ok, session, :starting} =
             Session.start(scope,
               provider: STTSession,
               options: STT.settings(config),
               private: private,
               finite_input_deadline: deadline,
               start_timeout: 5_000
             )

    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}, 5_000
    :ok = Session.ack(session, ready)
    wire = :sys.get_state(Keyword.fetch!(private, :agent_stream)).wire
    assert is_pid(wire)
    send(self(), {:frame, pcm})
    text = collect(session, deadline, nil, nil)
    assert :ok = Session.close(session)
    {wire, text |> String.downcase() |> String.split(~r/[^a-z]+/, trim: true)}
  end

  defp collect(session, deadline, turn, text) do
    remaining = deadline - System.monotonic_time(:millisecond)
    assert remaining > 0

    receive do
      {:frame, <<>>} ->
        case Session.finish_input(session, deadline) do
          :ok -> :ok
          {:error, :busy} -> Process.send_after(self(), {:frame, <<>>}, 5)
          {:error, reason} -> flunk("flush failed: #{reason}")
        end

        collect(session, deadline, turn, text)

      {:frame, pcm} ->
        size = min(3200, byte_size(pcm))
        <<frame::binary-size(^size), rest::binary>> = pcm
        # A pending event can win the race with a timer tick. As in ClipWorker,
        # only :busy guarantees this frame was never submitted to the provider.
        case Session.push_audio(session, frame) do
          :ok -> Process.send_after(self(), {:frame, rest}, div(size, 32))
          {:error, :busy} -> Process.send_after(self(), {:frame, pcm}, 5)
          {:error, reason} -> flunk("audio failed: #{reason}")
        end

        collect(session, deadline, turn, text)

      {:vxpipe_speech, %Event{session: ^session} = event} ->
        :ok = Session.ack(session, event)

        case event do
          %{kind: :speech_started} when is_nil(turn) ->
            collect(session, deadline, event.turn_ref, nil)

          %{kind: :transcript, turn_ref: ^turn} ->
            collect(session, deadline, turn, text)

          %{kind: :turn_ended, turn_ref: ^turn} when is_nil(text) ->
            collect(session, deadline, turn, event.text)

          %{kind: :input_finished} when is_binary(text) ->
            text

          _ ->
            flunk("unexpected transcription event #{event.kind}")
        end

      {:vxpipe_speech_closed, ^session, _} ->
        flunk("transcription closed before flush")
    after
      remaining -> flunk("missing Voxtral flush acknowledgement")
    end
  end
end
