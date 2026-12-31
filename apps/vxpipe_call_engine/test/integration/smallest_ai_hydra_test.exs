defmodule Vxpipe.CallEngine.Integration.SmallestAIHydraTest do
  use ExUnit.Case, async: false
  @moduletag :live_providers
  @moduletag :live_smallest_ai
  @moduletag :capture_log

  alias Vxpipe.CallEngine.RecognitionFixture
  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, Session}
  alias Vxpipe.Providers.SmallestAI.{Hydra, HydraSession}

  @prompt "Repeat exactly the sentence the caller says, once. Say nothing else."

  test "Hydra v1.1 acknowledges configuration and returns one audible response to a paced sentence" do
    tree = start_supervised!({CapabilityTree, owner: self()})
    {:ok, config} = Hydra.new(api_key: System.fetch_env!("SMALLEST_API_KEY"))
    config = Hydra.activate(config, %{system_prompt: @prompt}, [])

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: HydraSession,
               options: [],
               private: [config: config],
               owner: self()
             )

    try do
      assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}, 16_000
      assert :ok = Session.ack(session, ready)

      state = %{
        session: session,
        context: make_ref(),
        phase: :listening,
        due: now_ms(),
        deadline: now_ms() + 24_000,
        output: nil,
        audible: 0,
        pcm: RecognitionFixture.sentence_pcm() <> :binary.copy(<<0, 0>>, 16_000 * 12)
      }

      collect(state)
    after
      Session.close(session)
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp collect(%{session: session} = state) do
    if now_ms() >= state.deadline, do: flunk("Hydra timed out during #{state.phase}")
    wait = max(min(state.due, state.deadline) - now_ms(), 0)

    receive do
      {:vxpipe_speech, %Event{session: ^session} = event} ->
        assert :ok = Session.ack(session, event)
        track(event, state)

      {:vxpipe_speech_audio, %Audio{session: ^session} = audio} ->
        assert state.phase == :reply
        assert state.output.ref == audio.request_ref
        assert :ok = Session.validate_audio(session, audio)
        assert :ok = Session.ack_audio(session, audio)

        count =
          Enum.count(
            for <<sample::little-signed-16 <- audio.payload>>, abs(sample) > 100, do: true
          )

        collect(%{state | audible: state.audible + count})

      {:vxpipe_speech_closed, ^session, _} ->
        flunk("Hydra closed during #{state.phase}")
    after
      wait -> send_frame(state)
    end
  end

  defp send_frame(%{pcm: <<frame::binary-size(640), rest::binary>>} = state) do
    assert :ok = Session.push_audio(state.session, frame, response_context: state.context)
    collect(%{state | due: now_ms() + 20, pcm: rest})
  end

  defp send_frame(state), do: collect(%{state | due: state.deadline})

  defp track(%{kind: :speech_started}, %{phase: :listening} = state),
    do: collect(%{state | phase: :speaking})

  defp track(%{kind: :turn_ended}, %{phase: :speaking} = state),
    do: collect(%{state | phase: :thinking})

  defp track(%{kind: :response_started} = event, %{phase: :thinking} = state) do
    assert event.response_context == state.context
    assert {:ok, output} = Session.admit_output(state.session, event.turn_ref)
    collect(%{state | phase: :reply, output: output})
  end

  defp track(%{kind: :output_completed} = event, %{phase: :reply} = state) do
    assert event.request_ref == state.output.ref
    assert state.audible > 1000
    # The test measures received samples without physical playout.
    assert :ok = Session.settle_output(state.session, state.output, 0)
  end

  defp track(%{kind: :interrupted}, _), do: flunk("unexpected Hydra interruption")
  defp track(_, state), do: collect(state)
end
