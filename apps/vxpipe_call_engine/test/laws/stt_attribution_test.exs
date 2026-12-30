defmodule Vxpipe.CallEngine.STTAttributionTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws
  alias Vxpipe.CallEngine.Capability.SpeechToText.State
  alias Vxpipe.CallEngine.Capability.SpeechToText.Usage
  alias Vxpipe.CallEngine.Speech.{ConversationalSTT, Event, LocalTurnEnd, RecognitionWindows}
  alias Vxpipe.Providers.Deepgram.STTSession
  alias Vxpipe.Providers.ElevenLabs.STTProtocol

  # Decoder checks nonnegative ordered offsets. Only a new open turn can reach
  # this check. Equal boundaries cover adjacent windows and explicit zero.
  laws "only non-overlapping final windows contribute known audio" do
    law(first_window(), expects: RecognitionWindows.fits?(nil, 0, 400, nil))
    law(adjacent(), expects: RecognitionWindows.fits?(400, 400, 600, 600))
    law(earlier(), expects: RecognitionWindows.fits?(nil, 0, 400, 400))
    law(overlap(), expects: not RecognitionWindows.fits?(400, 300, 600, nil))
    law(overrun(), expects: not RecognitionWindows.fits?(nil, 0, 600, 400))
  end

  # The private acknowledgement is only needed after local initialization.
  # The queue and generation are exercised by the supervised session tests.
  laws "metadata cannot silently replace the native acknowledgement contract" do
    law(initialized(), expects: Event.late_ack?(:stt, :initialized))
    law(already_acknowledged(), expects: not Event.late_ack?(:stt, :provider_acknowledged))
    law(wrong_kind(), expects: not Event.late_ack?(:tts, :initialized))
  end

  # Tokens stand for exact allocations after the wrapper validates the inner event.
  laws "only the current preparing allocation can supply early usage evidence" do
    law(current(), expects: Usage.accept_ack?(:first, :first, :preparing))
    law(old(), expects: not Usage.accept_ack?(:second, :first, :preparing))
    law(absent(), expects: not Usage.accept_ack?(nil, nil, :preparing))
    law(ready(), expects: not Usage.accept_ack?(:first, :first, :ready))
  end

  # Configuration has validated the provider options. Telemetry's closed module
  # mapping and the actual disconnect are exercised at the capability boundary.
  laws "the wrapper selects the same failure provider as the native plan" do
    law(native(), expects: State.telemetry_provider(%{provider_module: STTSession}) == STTSession)
    law(transcript(), expects: wrapped_provider(false) == STTSession)
    law(acoustic(), expects: wrapped_provider(true) == STTSession)
  end

  # Before allocation we only unwrap a successfully configured recognizer.
  # The supervised test separately checks rejected wrapper input.
  laws "a failed initial reservation reports the same selected recognizer" do
    law(reservation_native(),
      expects:
        State.startup_failure(%{provider_module: STTSession}) ==
          {:error, :provider_start_failed, STTSession}
    )

    law(reservation_transcript(),
      expects:
        State.startup_failure(wrapped_state(false)) ==
          {:error, :provider_start_failed, STTSession}
    )

    law(reservation_acoustic(),
      expects:
        State.startup_failure(wrapped_state(true)) ==
          {:error, :provider_start_failed, STTSession}
    )
  end

  defp wrapped_provider(vad), do: State.telemetry_provider(wrapped_state(vad))

  defp wrapped_state(vad) do
    %{
      provider_module: ConversationalSTT,
      provider_options: [provider: STTSession, options: [], vad: vad]
    }
  end

  # The session_started decoder validates the session ID. The supervised room
  # tests check both protocol users through detach and hangup before audio.
  laws "a Scribe or Morse acknowledgement identifies that attempt before any transcript" do
    law(initial_session(),
      expects:
        STTProtocol.ready_fields("one") == [
          readiness: :provider_acknowledged,
          provider_request_id: "one"
        ]
    )

    law(replacement_session(),
      expects:
        STTProtocol.ready_fields("two") == [
          readiness: :provider_acknowledged,
          provider_request_id: "two"
        ]
    )
  end

  # Each allocation starts with no recognizer event. The session acknowledges
  # an event from its current inner allocation before making it available here.
  laws "readiness requires both sides and forwards only the recognizer's request ID" do
    law(no_recognizer(), expects: readiness(nil, true, false) == :waiting)

    law(warming_up(),
      expects: readiness({:provider_acknowledged, "first"}, false, false) == :waiting
    )

    law(activated(), expects: readiness({:provider_acknowledged, "late"}, true, true) == :waiting)

    law(warm(),
      expects:
        readiness({:provider_acknowledged, "first"}, true, false) == [
          readiness: :provider_acknowledged,
          provider_request_id: "first"
        ]
    )

    law(no_id(),
      expects:
        readiness({:initialized, nil}, true, false) == [
          readiness: :initialized,
          provider_request_id: nil
        ]
    )
  end

  defp readiness(evidence, detector?, activated?) do
    ConversationalSTT.ready_fields(%{
      ready?: activated?,
      recognizer_ready: evidence,
      detector_ready?: detector?
    })
  end

  # A non-nil token stands for an open turn. The reducer rejects retired
  # references and resolves provisional words before attributing a final.
  laws "idle silence cannot change the duration or request ID of the following turn" do
    law(idle_final(), expects: segment(idle(), false, 400, "idle") == idle())

    law(next_turn(),
      expects:
        segment(open(segment(idle(), false, 400, "idle")), true, 600, nil) ==
          %{active: :open, duration: 600, request_id: nil}
    )

    law(joined(),
      expects:
        segment(open(segment(idle(), true, 400, "first")), true, 600, "seal") ==
          %{active: :open, duration: 1_000, request_id: "seal"}
    )

    law(measured_zero(),
      expects:
        segment(open(idle()), false, 0, nil) == %{active: :open, duration: 0, request_id: nil}
    )
  end

  defp idle, do: %{active: nil, duration: nil, request_id: nil}
  defp open(state), do: %{state | active: :open}

  defp segment(state, words?, ms, id) do
    event = %Event{kind: :turn_ended, audio_duration_ms: ms, provider_request_id: id}
    LocalTurnEnd.attribute_final(state, event, words?)
  end
end
