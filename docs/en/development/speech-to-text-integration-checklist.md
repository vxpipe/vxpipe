---
title: Speech-to-text integration checklist
description: Realtime recognition, turn ownership, language hints and finite-stream settlement.
---

Apply the [shared setup checks](ai-model-integration-checklist.md) and the
[speech adapter checklist](providers-and-integrations.md#speech-adapter-checklist).

- **Qualify realtime input.** Implement `Speech.STTProvider` with pure
  `models/0` and `configure/1`. Match the descriptor's input format to the
  wire codec, sample rate, channels and framing. Trace saved model and
  language selections through validation to the actual request. Test
  automatic detection, supported hints, hint limits and unsupported
  selections for the model in the supported region.
  [Model language policies](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/model_languages.ex)
- **Declare recognition rules.** For native speech-to-text, bind each model
  variant to its provider protocol as in the [Scribe example](providers-and-integrations.md#speech-model-offerings).
  Keep hint limits, endpointing and supported controls specific to the
  selected variant. Test unsupported explicit settings independently of
  call-wide language preferences.
- **Bound ingress.** `push_audio/2` returns `:ok` when the bounded slot
  accepts the chunk. On `{:error, :busy}` the chunk was never accepted,
  earlier work remains valid, and the caller decides whether to retry.
  Exercise overload and the command deadline. If declaring `frame_input?`,
  implement `push_frame/2` through the same slot and preserve the provider
  bytes.
  [STT callbacks](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/stt_provider.ex)
- **Verify descriptor claims per mode.** Conversational STT requires
  `speech_start?: true` and one of `:provider_semantic`, `:provider_gap`,
  `:local_gap` or `:inferred_gap`. The last requires explicit
  `speech_start_evidence` of `:transcript` or `:local_acoustic`. Match
  `eager_end?` and `resume?` to emitted events. Eager end requires a
  provider semantic or gap endpoint. Match the ready event and usage
  identity to the descriptor. Flux and Gemini declare
  `:provider_acknowledged` and `:provider_reported` provenance. Inworld and
  Soniox declare `:initialized` and `:locally_measured`.
  [Descriptor validation](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/descriptor.ex)
- **Verify both local VAD settings for human STT.** By default the first
  nonempty transcript opens the turn and the speech-to-text endpoint closes it.
  Cover a final-only turn, interim replacement and late finals on an old
  turn reference. With `speech_to_text.vad: true`, Silero owns onset and
  end. Nonempty text can still open a turn after a missed onset. Provider
  finals contribute segments to the same turn. Silero confirms silence after
  512 ms. The runtime then allows 300 ms for speech to resume, giving about
  0.8 seconds of local silence in total. Verify that speech resuming during
  the window continues the same turn.
  [Caller turns](../usage/flows/telephony-and-models.md#caller-turns),
  [input and caller turns](speech-runtime.md#input-and-caller-turns)
- **Test local turn settlement.** When the resume window expires with
  committed text and no open segment, the turn ends immediately. Otherwise
  the runtime sends `input_activity(pid, :ended)` in audio order only when
  the inner mode declares `turn_finalize?`. With or without that command,
  test a final arriving during the wait and expiry with the latest text,
  possibly empty. The default final wait is 1 s. Later audio continues on
  the same stream.
  [Turn state machine](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/local_turn_end.ex),
  [runtime defaults](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/conversational_stt.ex)
- **Verify a saved call.** Run the common speech contract checks and an
  encoded protocol fixture. Exercise two turns, silence and resumed speech
  in a saved room with the selected service. Confirm the configured language
  behavior, cumulative transcripts and usage attribution.
  [Speech checks](ai-model-integration-checklist.md#shared-speech-checks)

## Recognize a finite clip

For a buffered recording, test the actual provider and model with
[`ClipRecognition`](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/clip_recognition.ex).
The adapter must implement `finish_input/1`, advertise `:finite_input` in
its recognition controls and configure a matching finite descriptor.
Validate languages, credentials and the exact mono, signed, little-endian
16-bit PCM format. Omit `vad` entirely on the
[agent selection](../usage/flows/telephony-and-models.md#agent-transcripts). A conversational endpoint such as
Flux's forced turn end cannot close this stream.

Declare `buffered_input?: true` in the protocol's `speech_protocol/0` or
`features/0` only after verifying that the provider can accept buffered
input and deliver its terminal event within five seconds. The local Morse
adapter is a working example. A transport that requires real-time pacing
cannot meet this guarantee for a 30-second clip.

- Check the authorized [model catalog](../usage/platform-api.md#tenants-flows-and-provider-catalogs).
  The speech-to-text entry must report `supports_agent_transcription: true`
  only for a model verified for buffered or paced input. For paced models,
  list the exact IDs in `streaming_agent_models` and verify the extra
  `supports_streaming_agent_transcription` flag. Exercise continuous
  playback and an abrupt end with no trailing silence. Confirm the final
  words arrive before the five-second settlement deadline. A paced test
  provides no evidence for enabling `buffered_input?` on that model.
  Test a live-only sibling or an adapter missing the callback as a negative
  case. Verify that private test models stay out of public discovery.
- Start a [fresh supervised job](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/clip_job.ex)
  for each clip. Each supervisor admits two jobs. The input limit is 30 s
  and 2,880,000 bytes. Monitor the job to detect failure and wait for its
  exit before requesting another slot. A full supervisor may still be
  processing the exit. Retry only within the new clip’s original deadline.
- Retry only a refused chunk or finish. Verify the last accepted chunk
  reaches the adapter before finish and no later chunk reaches it.
- Emit ordered final segments and one `:input_finished`. A successful
  finish request acknowledges input closure. It gives no guarantee that
  all text has arrived. Check repeated segments, a missing terminal,
  expiry during startup and cancellation during a blocked input call.
  Keep the combined text within 64 segments and 65,536 bytes including
  separators.
- For agent playback, count only the mono samples accepted by the speech-to-text model.
  The usage report records `submitted_audio_samples` once per attempt in
  `samples`, even if recognition is then cancelled. For example, two seconds
  at 16 kHz gives 32,000 samples. Keep provider-reported millisecond windows
  and charges separate. A refused chunk contributes nothing until accepted.
  Report the cumulative accepted count for each attempt. Repeating the same
  total is safe. Record the count at the selected rate. Calls can use
  different rates, so never infer a billable duration from this total.

Migrate the database and upgrade all readers before starting any writer that
records samples. Older readers reject this unit. Once a sample
measurement exists in a call fact, usage observation or amount, the migration
refuses to roll back. Keep a reader that understands `samples` for these calls.
Before a downgrade, stop sample writers and drain queued writes. Keep those
writers stopped until you restore support for samples.

### Check whether an agent can reuse a recognition socket

The speech-to-speech model marks the end of the reply. A recognizer can
produce several segments before that point. Stream only confirmed playback.
On the final playback receipt or interruption, flush pending words and
wait for acknowledgement before submitting the next range.

Voxtral Realtime 3.0 ends input per agent reply. Mistral
introduced [on-demand flush in Realtime 3.1](https://docs.mistral.ai/resources/release-notes/2026-12-21-voxtral-3-1-audio-family).
Run this paid check from the repository root to verify that the installed
3.1 adapter reuses its connection across two agent replies.

```sh
bin/livetests run --only live_mistral_agent_flush \
  apps/vxpipe_call_engine/test/integration/mistral_agent_flush_test.exs
bin/livetests release
```

The check uses one WebSocket and two existing recordings, with turn
detection disabled. It checks each phrase after its own
[`transcription.flush_done`](https://docs.mistral.ai/studio/audio/speech-to-text/transcribe-in-realtime#flush-pending-text-on-demand).
A session terminal, a missing acknowledgement or words from the other
phrase fail the check. The test makes no synthesis requests. It resubmits
a frame only when local backpressure prevented the provider from receiving it.

To check the separate human recognition path, use one connection and two
recorded sentences with provider turn detection enabled.

```sh
bin/livetests run --only live_mistral_31_human \
  apps/vxpipe_call_engine/test/integration/mistral_speech_to_text_test.exs
bin/livetests release
```

## Serve an existing model through another provider

First compare the host's supported variants, audio formats, authentication,
language hints, turn controls and messages with the original service. For
example, a host can serve Flux English and accept its transcript frames
without supporting `ForceEndTurn`.

1. **Declare the offering.** Reuse the [shared Flux variants](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/models/flux.ex).
   Give each provider its own public model IDs, upstream names and one default.
   Pass hard limits, defaults and per-model settings to
   [`STTOfferings.new/3`](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/stt_offerings.ex).
   An explicit setting replaces that field, including an empty list or
   `false`. Keep it within the model, host and protocol limits. For example,
   [direct Deepgram](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/deepgram/recognition.ex)
   defaults to zero hints and enables them for Multi.
2. **Bind the connection.** Resolve the serving provider's named credential
   for the tenant. Keep the endpoint, account and authentication in private
   configuration. [`STTBinding`](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/stt_binding.ex)
   checks that configuration against the selected offering before dialing.
   Test a swapped tenant, host and credential version with identical public
   options. Each mismatch must fail before opening a socket.
3. **Choose a protocol.** For compatible frames, reuse
   [`Protocols.Flux`](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/protocols/flux.ex)
   and advertise only supported controls. A cumulative stream that needs
   forced boundaries cannot use local VAD without that command. See the
   [restricted host fixture](../../../apps/vxpipe_call_engine/test/support/speech/compatible_stt.ex).
   Keep fixtures out of the installed provider registry.
4. **Verify attribution.** Reopen a saved Flow and check the pinned model,
   ordered hints and outbound request. Confirm that usage, failures and
   credential lookup identify the serving provider. Test a genuine request ID
   arriving after input, a disconnect before audio and a repeated final.
   Count each measured audio window once, even after local turn settlement.
   Leave unknown amounts absent. Test unmeasured attempts separately from
   numeric totals.

### Translate a different stream

Implement [`STTProtocol`](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/stt_protocol.ex)
for the host's startup, readiness, decoding, audio, finalization and close
operations. Use [`STTStream`](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/stt_stream.ex)
for session lifecycle and ordering. If only one model needs a different
initial message, override its protocol and delegate the unchanged callbacks
as in the [Multi fixture](../../../apps/vxpipe_call_engine/test/support/speech/multi_segment_protocol.ex).
Fail a malformed message without retrying another decoder.

For independently keyed segments, emit revisions with stable, increasing
keys and signal a pause separately. A replay of final A saying “no” adds
nothing. A distinct final B saying “no” yields “no no”. A final alone cannot
close the conversation. Check both local and provider endpointing with the
[segment fixture](../../../apps/vxpipe_call_engine/test/support/speech/segment_protocol.ex).
Keep local segment keys separate from provider request IDs. Verify the real
service in a tagged integration test before enabling it for users.

## Provider-specific deviations and reusable handling

Map provider commits and endpoints to the existing transcript segment and
turn contracts. With local VAD, reuse the shared turn settlement logic.

| Integration | Difference and Vxpipe handling |
| --- | --- |
| ElevenLabs Scribe | Manual commit uses `:local_gap` and counts idle PCM toward its 20 s wire commit budget. Only continuous (VAD-commit) mode advertises per-turn finalization. It accumulates committed segments, requests a flush after a subsequent draft stays stable for 1.5 s by default, and settles on an empty provider keepalive after committed text when no draft remains. [Manual session](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/elevenlabs/stt_session.ex), [continuous session](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/elevenlabs/continuous_stt.ex) |
| Deepgram Flux | If both language fields are omitted, the saved `flux` alias uses `flux-general-multi` without hints. Per-model `languages: ["en"]` alone selects `flux-general-en` without hints. Setting `conversation_languages` pins the alias to `flux-general-multi`. An empty list sends no hints. A list such as `["en"]` sends one `language_hint` per supported code in order. `EagerEndOfTurn` maps to `:eager_turn_ended`, `TurnResumed` to `:turn_resumed` and `EndOfTurn` to `:turn_ended`. Local finalization uses `ForceEndTurn`. [Alias cases](../../../apps/vxpipe_call_engine/test/vxpipe/providers/deepgram/flux_compatibility_test.exs), [wire fixture](../../../apps/vxpipe_call_engine/test/vxpipe/providers/deepgram/flux_languages_test.exs), [turn events](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/protocols/flux.ex), [socket](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/deepgram/stt_socket.ex) |
| Gemini Transcribe Live | Local finalization sends `audioStreamEnd` for an active utterance. The adapter waits for both activity end and final text before emitting the provider turn end. Test either arrival order. On renewal or `goAway`, finish known turns and wait for the old socket to terminate before starting its successor. If activity may be in flight, flush and allow 500 ms for detection. A later start can be missed. Hold up to two seconds of new PCM or 200 operations until setup is acknowledged. Overflow or failed setup ends recognition. [Renewal tests](../../../apps/vxpipe_call_engine/test/vxpipe/providers/google/stt_session_test.exs), [STT session](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/google/stt_session.ex) |
| AssemblyAI, Sarvam and Inworld | Local VAD selects manual turn detection. Only that mode advertises per-turn finalization. AssemblyAI flushes buffered audio before `ForceEndpoint`. Sarvam sends `speech_end` and Inworld sends `endTurn` when audio has arrived since the boundary. [AssemblyAI](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/assemblyai/stt_session.ex), [Sarvam](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/sarvam/stt_socket.ex), [Inworld](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/inworld/stt_socket.ex) |
| Fish Audio | Per-turn finalization sends `finalize`. A `draft` updates the transcript and a `committed` event ends the provider turn. Finishing the stream sends `audio_done`. Terminal proof requires `session_done` with no open turn followed by a normal or no-status peer close. [Commands](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/fish_audio/stt_socket.ex), [turn events](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/fish_audio/stt_turns.ex), [terminal proof](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/fish_audio/stt_session.ex) |
| Cartesia Ink and Soniox | Both support finite input and leave per-turn finalization disabled. Local VAD uses the bounded wait for unsettled text. Soniox's final `<end>` marker closes an open provider turn with the committed text. [Ink descriptor](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/cartesia/stt_session.ex), [Soniox descriptor](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/soniox/stt_session.ex), [marker handling](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/soniox/stt_turns.ex) |
| Morse Code API | Vxpipe requests a VAD commit after 840 ms of PCM silence, longer than the 420 ms word gap. A nonempty committed segment ends the provider turn. Inactivity leaves a draft provisional. Local VAD uses the bounded wait for unsettled text. [Wire profile](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/morse_code/remote/stt.ex), [turn handling](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/morse_code/remote/stt_session.ex) |
