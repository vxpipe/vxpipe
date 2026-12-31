---
title: Speech-to-speech integration checklist
description: Duplex session admission, conversation state, tools and recovery acceptance.
---

Apply the [shared connection, release and speech checks](ai-model-integration-checklist.md).

## Speech-to-speech

Record supported operations for the exact model and API route used by the
adapter.

- **Register the adapter.** Implement `Speech.STSProvider` with pure
  `models/0` and `configure/1`. Register the `:sts` module in the provider
  manifest. Bind each variant to its session with a
  [two-way offering](providers-and-integrations.md#speech-model-offerings).
  For a family with both continuous and turn-based models, verify the
  selected protocol, hold behavior, transcript settlement and resumption
  for each ID. Pass the pinned prompt, authorized tool
  declarations and credentials privately. Return public settings, native
  input and output PCM formats, readiness and usage identity in the
  descriptor.
  [Provider contract](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/sts_provider.ex),
  [lookup](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/capability_catalog.ex),
  [activation](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech_to_speech_runtime.ex)
- **Declare both transcript streams.** Set `input_transcript?` and
  `output_transcript?` on the selected session profile. The catalog derives
  `requires_input_stt` and `requires_output_stt` from these booleans. Verify
  the configured descriptor and the provider’s acknowledgement against
  the requested streams. Reject options that disable a promised stream.
  Only use `:transcript_end` when the session supplies native output text.
- **Verify transcript ownership before startup.** Use the exact saved STS
  offering, including selection-only sessions. Resolve saved speech-to-text aliases
  with their language hints. Exercise inherited model choices, transfer targets
  and phone fallback in the [compiler tests](../../../apps/vxpipe_call_engine/test/vxpipe/call_engine/flow/model_consumers_test.exs).
  Check that historical calls keep their original bytes and that a missing or
  inconsistent source pin fails [stored plan checks](../../../apps/vxpipe_persistence/test/vxpipe/persistence/entry_opening_codec_test.exs).
- **Test independent caller speech-to-text.** Compile a private plan with
  `transcript_policy: :selected`. Send conflicting text from the caller’s
  speech-to-text model and the speech session in both orders. Check that the selected
  turn reaches authorized recipients once, including after a greeting. A
  transfer, hold or permission change must invalidate pending inference.
  Leave provider interruption and native transcription settings intact.
  In the [Live 3 room checks](../../../apps/vxpipe_call_engine/test/integration/fish_audio_live_3_test.exs),
  use the offline integration test to verify the reply ID and the absence
  of a speculative turn link. Run the two hosted checks separately with
  `bin/livetests run --only live_fish_independent` and
  `bin/livetests run --only live_fish_native`, passing the test file to
  each command. Verify audible frames and completed playout for both.
  Repeat through [saved WebRTC calls](../../../apps/vxpipe_console/test/integration/conversational_speech_test.exs).
  Use `bin/livetests run --only TAG apps/vxpipe_console/test/integration/conversational_speech_test.exs`
  with one tag at a time. Check `live_web_fish_legacy` across a republish,
  `live_web_fish_draft` in the private Dialer, `live_web_fish_native`
  without caller STT and `live_web_fish_independent` with it. These tests
  use a controlled language model and a real Fish connection. The Dialer
  verifies private messages through authorized inspection only.
- **Choose the reply owner.** Resolve the inherited speech selection first.
  For a model that needs the participant’s language model, set
  `requires_llm: true` on its public model and `llm_reply?: true` on its
  session descriptor. Check that the editor and startup resolve the same
  `capabilities.llm` independently of the speech credential. Exercise draft,
  publication, agent overrides, switching to a self-contained model and
  transfer rollback. For caller audio, invoke the participant LLM only on a
  committed turn. Send only authorized speech to the ordered reply slot.
  Verify cancellation, receipt and local playout in both arrival orders.
  [Selection](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/response_path.ex),
  [reply state](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/llm_reply.ex),
  [room tests](../../../apps/vxpipe_call_engine/test/vxpipe/call_engine/room_authority/speech_with_llm_test.exs)
- **Models and voices.** Validate the startup model, voice and any language
  or backend model separately. Test the saved picker selection against the
  provider's session configuration. Expose one recommended model and the
  voice option name where applicable. Record whether voices are fixed,
  curated, fetched per account, or supplied by ID, and whether changing
  voice requires a fresh session.
  [Catalog contract](../../../apps/vxpipe_call_engine/test/vxpipe/call_engine/speech/model_catalog_test.exs),
  [voice ID round trip](../../../apps/vxpipe_call_engine/test/vxpipe/call_engine/provider_voice_catalog_test.exs)
- **Setup and readiness.** Bind the event channel before blocking I/O. Run
  provider startup under the allocation supervisor and honor the startup and
  command deadlines. Admit media only at the declared readiness level
  (`:initialized` or `:provider_acknowledged`). For negotiated sessions,
  validate the promised model, audio formats and turn settings the protocol
  acknowledges. Exercise any signed-session preparation and cleanup on setup
  failure, owner loss and normal close. Verify that revoked credentials
  block new sessions. Keep the allocation across ordinary turns. When
  preparing it in advance, adopt it before delivery. Emit semantic events
  via `Speech.Event.emit/3` and have the consumer acknowledge them before
  acting.
  [Event contract](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/event.ex),
  [adoption](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/session.ex),
  [allocation startup](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/session_tree.ex)
- **Duplex descriptor.** Declare and test `output_shape` (`:turns` or
  `:continuous`), `output_settlement` (`:transcript_end` or
  `:generation_boundary`), `barge_in` (`:room` or `:provider`), `continuity`
  (`:resumption_handle`, `:history_reseed` or `:none`),
  `tool_cancellation?`, `hold` (`:stop` or `:mute`), `input_cutover` (`nil`
  or `:close` with `hold: :stop`), and `history_reconciliation?` (must be
  false for provider-owned barge-in). Implement `set_input_hold/2` for
  `:mute` and `append_history/2` for `:history_reseed`.
  [Descriptor validation](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/descriptor.ex),
  [callback checks](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/session_tree.ex)
- **VAD and response ownership.** Include the selected `turn_control` in
  `turn_control_supported`. External control requires
  `endpointing: :external`. Provider and hybrid control require
  `speech_start?: true`. Both accept `:provider_semantic` or
  `:provider_gap`. Only provider control accepts `:inferred_gap`. Exercise
  each supported mode. External control uses selected human STT boundaries.
  Hybrid control uses provider onset and the human STT end. Local STT VAD
  belongs to the recognizer. Test typed input where supported and explicit
  errors for unsupported operations.
  [Controller validation](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/descriptor.ex),
  [room controller fixtures](../../../apps/vxpipe_call_engine/test/vxpipe/call_engine/room_authority/sts_transcript_modes_test.exs)
- **Input admission.** Feed STS only authorized source frames from the bound
  connection and epoch. Exercise its bounded queue independently of human
  STT. `{:error, :busy}` means the chunk was not accepted. Order explicit
  activity behind accepted PCM and reject stale frames and acknowledgements
  on cutover.
  [Ingress fixtures](../../../apps/vxpipe_call_engine/test/vxpipe/call_engine/media/sts_ingress_test.exs)
- **Openings and output admission.** Prove fixed or generated openings
  follow their own readiness and completion rules. A fixed opening must
  preserve its text and an opening must not create caller input. Keep
  automatic or unsolicited audio behind room admission, including during
  setup, hold and transfer. Bind each admitted response to an engine-owned
  identity, grant exact playback credit, and keep input and interruption
  responsive while the sink is blocked. With `response_start?: true`,
  implement atomic `submit_input/3` and associate response starts and tool
  calls with the accepted engine context. After policy checks the consumer
  calls `Session.admit_output/2`. Submit one PCM chunk at a time against the
  granted output reference. Emit `:output_completed` after the last matching
  credit.
  [Producer protocol](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/sts_provider.ex),
  [origin and admission fixtures](../../../apps/vxpipe_call_engine/test/vxpipe/call_engine/speech/sts_input_context_test.exs)
- **Transcript and playback evidence.** Declare the source for caller and
  agent text (`input_transcript?`, `output_transcript?` for native text)
  independently of response control. Keep provider IDs private and retain
  the original turn association for delayed finals. Test missing, late,
  revised and out-of-order text, including text that spans continuous
  audio. With native agent text, wait for generation, transcript settlement
  and local playout before releasing the output slot. On interruption
  publish only words supported by the playback evidence. Check remote
  audibility separately for every provider.
  [Transcript settlement](../../../apps/vxpipe_call_engine/test/vxpipe/call_engine/capability/sts_transcript_settlement_test.exs)
- **Audio-only output.** Run the [selection matrix](../../../apps/vxpipe_call_engine/test/vxpipe/call_engine/flow/transcript_selection_test.exs)
  with and without separate caller and agent speech-to-text. Check disabled,
  explicitly inherited and independent agent choices. For Hydra, test the
  [opt-in hosted exchange](../../../apps/vxpipe_call_engine/test/integration/smallest_ai_hydra_test.exs)
  with `bin/livetests run --only live_smallest_ai apps/vxpipe_call_engine/test/integration/smallest_ai_hydra_test.exs`.
  This uses paid audio and needs `SMALLEST_API_KEY`. Save a private
  fixture with an explicit [model for finite clips](speech-to-text-integration-checklist.md#recognize-a-finite-clip)
  on the agent. Dial the saved Flow, then publish and reopen it. Check the
  pinned model after a transfer and after switching to native transcripts.
  Confirm that a second reply can play while the first
  transcript is pending. Check the exact audio prefix after interruption,
  the saved words, the next model request and the separate caller and agent
  usage attempts. Repeat after a transfer and verify that a late result
  from the previous agent cannot be published.
- **Interruption and duplex.** Test room-owned barge-in and provider-owned
  overlap as applicable. Include short backchannels and sustained overlap.
  Verify provider acknowledgement or local fencing, the played-duration
  cutoff, rejection of stale audio and a clean next turn. Test hold and
  source replacement for audio leaking across permission changes. For a
  source-controlled cutover, reopen only after the fresh epoch is armed.
  [Overlap and played text](../../../apps/vxpipe_call_engine/test/vxpipe/call_engine/room_authority/sts_duplex_call_test.exs),
  [source cutover](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/room_authority/sts_source_cutover.ex)
- **Tools and delegation.** Run only authorized tools through the shared
  executor. Record whether the session exposes native calls, uses a
  delegated backend, or has no tool support. Verify call/result identity,
  multiple pending calls, duplicates, denials, cancellation, late results
  and continuation as applicable. Check whether tool work can continue
  while speech proceeds. Keep tool completion and spoken completion
  distinct and prevent replay of side effects on reconnect. Deliver a result
  through `submit_input/3` with current response context for origin-aware
  sessions, or `send_tool_result/3` for context-free sessions that support
  tools.

  Test a pending tool result that arrives during hold, including a transfer
  hold. With `hold: :stop` and `input_cutover: nil`, the capability holds
  input and fences output locally. For external or hybrid turn control, it
  stops with `:unsafe_hold` if input is still active. On an open held
  session, expect `{:error, :held}` and verify delivery after release. With
  `hold: :mute`, the capability calls `Session.set_input_hold/2` with
  `true`. Verify that an authorized result reaches the provider during hold.
  [Tool-result callbacks](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/sts_provider.ex),
  [hold behavior](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/capability/speech_to_speech/hold.ex),
  [result admission](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/capability/speech_to_speech/response_origins.ex)
- **Continuity and usage.** Verify expiry and reconnect through native
  resumption, bounded reseeding from committed history, or explicit loss of
  continuity. When continuity is supported, prove remembered context on an
  actual replacement connection and fence its predecessor. Test ambiguous
  recovery without replaying uncertain input or duplicating history on
  resume. Attribute STS, caller transcription and delegated model usage separately
  and keep resumption data private.
  [Transcript settlement](../../../apps/vxpipe_call_engine/test/vxpipe/call_engine/capability/sts_transcript_settlement_test.exs),
  [delegated usage](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/openai/gpt_live_usage.ex)
- **Saved-room acceptance.** Run the STS conformance fixtures and a local
  wire fixture for network adapters. Exercise a saved room and run
  hosted-provider checks in the default-excluded live lane. Use one STS
  session for speech output and verify the configured reply owner. Cover
  an opening, audio in both
  directions, several turns, barge-in, an authorized tool round trip where
  supported, and the declared recovery behavior. Check audibility on the
  supported client or carrier.
  [Conformance](../../../apps/vxpipe_call_engine/test/vxpipe/call_engine/speech/sts_conformance_test.exs),
  [hosted fixture](../../../apps/vxpipe_call_engine/test/integration/gpt_live_hosted_test.exs),
  [saved WebRTC checks](../../../apps/vxpipe_console/test/integration/conversational_speech_test.exs),
  [output credit and settlement](speech-runtime.md#output-credit-and-settlement)

## Interrupted output transcripts

Classify each speech model in the [cutoff inventory](../../../apps/vxpipe_call_engine/test/support/cutoff_models.ex).
Use output timing only. Match the active turn and output reference and
require local playback to cover a provider receipt. Test fragments spanning
word boundaries, receipts ahead of playback and missing offsets. Never
derive a word position from the fraction of generated audio played.
Check the next request and transcript permissions after interruption.
Run a [model-specific live case](testing.md#speech-cutoff-tests) after the
offline session tests pass.

For continuous output, replay a silent lead, a quiet onset and two replies
with captions arriving both before and after the matching audio. Verify the
published text and the history sent on reconnect. GPT-Live supplies
[approximate fragment times](https://developers.openai.com/api/docs/guides/live-conversations#transcript-deltas).
The adapter measures retained silence in each reply. A local idle timer can
close playback without advancing the provider's audio clock. A late caption
cannot revise a reply that has already settled.

For sessions that mute input or restore history on reconnect, test a final
audio credit during a history update and incoming audio before the mute
acknowledgment. The consumer must wait for the provider's reply while the
channel keeps accepting provider events. A provider exit must settle the
pending command even if the session still has usage reports to deliver.

At interruption, keep complete captions. Count a started word in a partial
caption only when the text gives a usable boundary. A space later in a
Chinese or Thai phrase does not establish where its first word ends. Keep
the preceding complete captions in that case. When testing character timing,
include punctuation without surrounding spaces and combining marks. A
provider's explicit word or spoken-text receipt takes priority.

## Provider-specific deviations and reusable handling

Reuse the session profile that matches the provider's turn evidence,
interruption owner, tool lifecycle and continuity. Keep wire events within
the adapter and preserve the room's admission, playback and tool contracts.

| Integration | Difference and Vxpipe handling |
| --- | --- |
| ElevenLabs Realtime | Provider turn evidence, room barge-in and `:transcript_end` text settlement. Named and account voice IDs pass through to setup. On interruption the adapter emits `:tool_cancelled` for pending calls on that response. With `hold: :stop` and `input_cutover: :close`, the capability fences output and stops as `:input_cutover` on hold or an input-origin cutover. Unexpected socket loss stops the provider as `:session_failed` (`continuity: :none`). Realtime maps `response.function_call_arguments.done` to a call and sends a `function_call_output` via `conversation.item.create`. The separate signed-agent protocol uses `client_tool_call` and `client_tool_result` and has a remote-agent lease with checked cleanup. [Profile](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/elevenlabs/realtime_session.ex), [Realtime codec](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/elevenlabs/realtime.ex), [agent codec](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/elevenlabs/agent_protocol.ex) |
| Fish Audio Realtime1-Mini | Use the [shared Realtime session](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/realtime/session.ex) with the [Fish handshake](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/fish_audio/realtime.ex). Require the effective session update before admission. The server continues after tool output. Check that a cancelled or duplicate result cannot start another reply. |
| Fish Audio Live 3 | The [Duplex Converse session](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/fish_audio/live_session.ex) owns the microphone and speaker. The participant LLM owns tools and reply text. Check that tentative turns produce no effects, that each reply has a fresh wire ID and that an interrupted receipt contributes only its locally heard prefix. |
| Gemini Live Duplex 1 | The [Live Interactions session](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/google/duplex_session.ex) shares voice discovery with Gemini Live 1 and 4 Live. It uses a separate interaction and transcript stream, paced input, and burst playback. Test source fencing on reattachment and cumulative usage on close. |
| Gemini Live | Select provider detection or disable automatic detection and send explicit activity. Setup sends a prebuilt voice name. The adapter declares `:generation_boundary` text settlement and `hold: :stop`. Calls, results and cancellations carry native call IDs. Resume uses a private handle at an unambiguous, idle, playback-settled checkpoint. [Setup](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/google/sts.ex), [descriptor](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/google/sts_session.ex), [resumption](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/google/sts_resumption.ex) |
| OpenAI GPT-Live | Configure the speech model, voice and delegated Responses model separately. Caller turns are inferred for publication from input transcript timestamps and the duration of caller audio pushed since the last fragment. The provider controls responses and barge-in. Continuous agent PCM is segmented separately for playback. Hold mutes input on the open session via `set_input_hold/2`. The descriptor declares `tool_cancellation?: false`. The adapter tracks host calls and continues a completed tool delegation once all pending results return. On supported reconnect, reseed from published history and carry late results from tracked calls into replacement context. [Session](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/openai/gpt_live_session.ex), [caller inference](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech/duplex/turn_inference.ex), [delegation](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/openai/gpt_live_delegation.ex) |
| Morse duplex | Credential-free local reference with the GPT-Live duplex facts. Exercise continuous output, provider-owned overlap, mute hold and scripted history reseed. [Morse session](../../../apps/vxpipe_call_engine/lib/vxpipe/providers/morse_code/duplex_sts_session.ex), [profile](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/provider/morse_code_duplex/profile.ex) |
