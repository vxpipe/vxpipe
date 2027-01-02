# Changelog

## Unreleased

### Added

- Set `VXPIPE_WEBRTC_PCM_REUSE=true` to try decoding WebRTC microphone
  audio once for both transcription and the room mixer. If packets arrive
  out of order, the mixer resumes decoding independently. This experiment
  is off by default. [#161](https://github.com/vxpipe/vxpipe/pull/161)

### Changed

- Live Audio Quality reports read current measurements from memory. VxPipe
  saves a recovery copy every 30 seconds and sends final results when the
  stream changes or the call ends, reducing PostgreSQL traffic.
  [#155](https://github.com/vxpipe/vxpipe/pull/155)
- VxPipe reads seven call fields instead of all 41 when saving or reporting
  usage. A retry no longer loads the entire flow plan again.
  [#151](https://github.com/vxpipe/vxpipe/pull/151)
- VxPipe makes fewer PostgreSQL queries when saving call history. Once it
  verifies the room, it can save new events such as playback progress with
  a single insert. Hangup and usage accounting keep their existing checks.
  [#150](https://github.com/vxpipe/vxpipe/pull/150)
- VxPipe now encodes each outgoing audio message once for turn-based
  ElevenLabs Scribe transcription and Google Gemini speech-to-text and
  speech-to-speech sessions. Providers receive the same audio.
  [#156](https://github.com/vxpipe/vxpipe/pull/156)
- VxPipe sends microphone audio directly to the conversational recognizer,
  saving two internal messages per frame while still waiting for acceptance.
  [#157](https://github.com/vxpipe/vxpipe/pull/157)

### Fixed

- Callers can be heard again when the last listener leaves and rejoins.
  VxPipe also stops decoding room input when nobody can hear it and no
  individual recording needs it.
  [#160](https://github.com/vxpipe/vxpipe/pull/160)
- If a recognizer fails immediately after reporting that it is ready, VxPipe
  can still record that acknowledgement. Closing a stream with audio in
  flight no longer looks like a provider failure when the reply arrives late.
  [#157](https://github.com/vxpipe/vxpipe/pull/157)

## 0.9.0-rc.5 - 2027-01-02

### Added

- Set `SIP_PENDING_CALL_LIMIT` to allow between 1 and 128 incoming invitations
  to wait for a decision on each SIP listener. The default stays at 16.
  [See how the two limits interact](docs/en/usage/flows/sip.md#listener-capacity).
  [#149](https://github.com/vxpipe/vxpipe/pull/149)

## 0.9.0-rc.4 - 2027-01-01

### Fixed

- Concurrent calls for the same tenant can now save usage independently.
  Usage calculations now cover only the affected provider attempt. Retrying
  an event repairs missing amounts for that attempt and leaves unchanged rows
  in place. [Allow time for the usage index to build](docs/en/usage/upgrade.md)
  when upgrading.
  [#146](https://github.com/vxpipe/vxpipe/pull/146) [#148](https://github.com/vxpipe/vxpipe/pull/148)

## 0.9.0-rc.3 - 2027-01-01

### Added

- Set `SIP_LISTENER_CALL_LIMIT` to adjust the incoming invitation limit for
  each Asterisk, Telnyx SIP or local SIP listener. The default stays at 128.
  [#137](https://github.com/vxpipe/vxpipe/pull/137)

## 0.9.0-rc.2 - 2027-01-01

### Added

- Connect a coding agent with step-by-step instructions in onboarding or
  **Settings → [Platform MCP](docs/en/usage/platform-mcp.md#connect-a-client) → Setup**.
  Use **Connections** to review authorized clients and revoke access.
  [#136](https://github.com/vxpipe/vxpipe/pull/136)

### Fixed

- Cancelling a request to revoke MCP access returns keyboard focus to the
  selected client’s **Revoke access** button.
  [#136](https://github.com/vxpipe/vxpipe/pull/136)

## 0.9.0-rc.1 - 2027-01-01

### Added

- Choose [Gemini 3.8 Flash or Flash-Lite](docs/en/usage/flows/telephony-and-models.md#google-gemini-text-to-speech)
  for streaming text-to-speech through Google AI Studio. New selections default
  to Flash. Saved 3.1 Preview selections keep their model and voice. Switch
  before Google retires the preview on 30 January 2027.
  [#123](https://github.com/vxpipe/vxpipe/pull/123)
- Choose [Mistral Voxtral Mini 3.1 Transcribe Realtime](docs/en/usage/flows/telephony-and-models.md#smallestai-hydra)
  for callers, human participants and voice agents. New Mistral speech-to-text
  selections default to 3.1. Hydra agents reuse one recognition connection
  across replies and interruptions. Saved 3.0 selections keep using 3.0.
  [#120](https://github.com/vxpipe/vxpipe/pull/120)
- Connect [Smallest.ai Hydra v1.1](docs/en/usage/flows/telephony-and-models.md#smallestai-hydra)
  for voice conversations. Keep agent transcription off, inherit the call’s
  speech-to-text model, or select a compatible model for that agent. With
  Mistral Voxtral, recognition starts during playback and an interruption
  excludes the rest of the reply.
  [#108](https://github.com/vxpipe/vxpipe/pull/108)
- Speech adapter authors can [test finite audio clips](docs/en/development/speech-to-text-integration-checklist.md#recognize-a-finite-clip)
  with the built-in Morse model and verify that all final segments
  arrive before the stream closes. With a private audio-only fixture,
  [check which words enter history](docs/en/development/speech-runtime.md#output-credit-and-settlement)
  when a caller interrupts an agent. Usage reports distinguish accepted
  samples from provider-reported durations and charges.
  [#96](https://github.com/vxpipe/vxpipe/pull/96) [#99](https://github.com/vxpipe/vxpipe/pull/99) [#101](https://github.com/vxpipe/vxpipe/pull/101)
- Open [Review](docs/en/usage/flows/index.md#review-a-flow) in the flow editor
  to find errors and warnings, jump to the affected setting and see which
  agents use each model. Review explains when caller transcription is required,
  keeps your selected speech-to-text model and lists any staff who share it.
  Cost Preview checks prices daily and shows peak hours and holiday exceptions.
  An open preview applies dated changes at midnight UTC and catches up after
  your device wakes. Its per-minute estimate includes peak and off-peak rates
  for standard calls, including offers that exclude batch jobs.
  It counts caller and agent speech recognition separately, even when both
  use the same model.
  When an estimate is unavailable, you can still see saved IDs, known prices
  and **Unknown** for missing prices or names.
  [#91](https://github.com/vxpipe/vxpipe/pull/91) [#98](https://github.com/vxpipe/vxpipe/pull/98) [#99](https://github.com/vxpipe/vxpipe/pull/99) [#101](https://github.com/vxpipe/vxpipe/pull/101)
- Authorized call inspections now identify the caller and agent transcript
  sources for each speech-to-speech agent, including transfer destinations.
  [#93](https://github.com/vxpipe/vxpipe/pull/93)
- Check whether a speech-to-speech model needs a separate speech-to-text model
  for the caller or agent with `requires_input_stt` and `requires_output_stt` in the
  [model catalog](docs/en/usage/platform-api.md#tenants-flows-and-provider-catalogs).
  When a model needs help transcribing agent audio, [set speech-to-text on
  that agent](docs/en/usage/flows/telephony-and-models.md#agent-transcripts).
  Choose a model with `supports_agent_transcription`. The caller and agent can
  use the same model independently. Each published version keeps its choices.
  [#88](https://github.com/vxpipe/vxpipe/pull/88) [#101](https://github.com/vxpipe/vxpipe/pull/101)
- [Test an incoming draft](docs/en/usage/flows/index.md#test-an-incoming-draft)
  from **Dialer** in the flow editor. Talk through
  your browser, press keys to navigate menus, and follow the transcript,
  variables and transfers as they happen. Choose **End call** to review
  the result, then try another draft. Changes save before dialing.
  Test calls stay out of Calls and expire one hour after creation.
  Staff phones can ring, models can incur charges, and tools can update
  external systems.
  [Signed webhooks](docs/en/usage/integrations.md#verify-a-delivery)
  identify the draft and include the deadline for a response.
  [#84](https://github.com/vxpipe/vxpipe/pull/84)
- Try a prerelease with its exact container image tag, such as
  `ghcr.io/vxpipe/vxpipe:0.9.0-rc.1`. Publishing a GitHub prerelease leaves
  `latest`, Railway and the documentation website unchanged.
  [#64](https://github.com/vxpipe/vxpipe/pull/64)
- Check the latest stable VxPipe release at `https://vxpipe.com/latest-version.txt`.
  The documentation workflow publishes the version as one line of plain text.
  [#64](https://github.com/vxpipe/vxpipe/pull/64)
- During tenant setup, see which voice, decision model and telephony
  capabilities your services cover. Hover over a service or focus it with the
  keyboard to see what it provides. Platform service managers can also
  connect a service for all tenants from the same screen.
  [#71](https://github.com/vxpipe/vxpipe/pull/71)
- Superadmins and users who can create tenants now see a sidebar notice
  when a newer stable VxPipe release is available. Select **How to update**
  to open the [upgrade guide](docs/en/usage/upgrade.md).
  [#67](https://github.com/vxpipe/vxpipe/pull/67)
- When a caller interrupts an agent, Call Details can show the spoken part
  of the reply. Vxpipe uses the model's timing or interruption receipt and
  the confirmed playback position to keep the next reply in context.
  GPT-Live accounts for silence before speech and keeps delayed captions
  with the right reply when their timestamps identify it. Character timing
  from ElevenLabs and Soniox respects punctuation between Arabic and Hindi
  words. This also applies to Hebrew on Soniox. MiniMax keeps a started word
  intact even when its subtitles split that word across several timestamps.
  [#25](https://github.com/vxpipe/vxpipe/pull/25) [#27](https://github.com/vxpipe/vxpipe/pull/27) [#83](https://github.com/vxpipe/vxpipe/pull/83)
- Run a speech-to-speech agent with Fish Audio Realtime1-Mini, or pair
  Live 3 with your own language model for replies and tools. Both support
  voices from your Fish Audio workspace.
  [#23](https://github.com/vxpipe/vxpipe/pull/23)
- Check `requires_llm` in the speech-to-speech model catalog to see whether
  an agent needs a separate language model.
  [#23](https://github.com/vxpipe/vxpipe/pull/23)
- Choose Gemini Live 1 (recommended) or Gemini 4 Live for turn-based calls,
  or Gemini Live Duplex 1 for continuous conversation. Search Google AI Studio’s
  expanded voice library with all three models.
  [#23](https://github.com/vxpipe/vxpipe/pull/23)
- Choose OpenAI GPT-Live 1.1 or 1.2 for speech-to-speech agents. You can
  keep the same connection and choose the voice and delegated model separately.
  [#23](https://github.com/vxpipe/vxpipe/pull/23)

### Changed

- The [Dialer](docs/en/usage/flows/index.md#test-an-incoming-draft) asks
  before saving edits for a test call. Choose **Save draft & Proceed** to
  test the draft without publishing, or **Cancel** to keep editing. You
  can still call an unchanged draft directly. If a manual save finishes
  while you decide, the prompt stays open and uses that save when you proceed.
  [#104](https://github.com/vxpipe/vxpipe/pull/104)
- The [flow editor](docs/en/usage/flows/transfers.md#trace-transfers-on-the-canvas)
  arranges agents below Entry and shows transfers as curved arrows. Select an
  agent to see solid blue incoming transfers and dotted outgoing transfers.
  Click empty space to see the whole flow again. In the side column, arrows
  curve around intervening cards and follow separate paths when they share
  a gap. When an agent can transfer to three others, a return arrow no
  longer hides a transfer label. Restoring a deleted agent key leaves other
  cards in place and gives the restored card its own spot.
  [#100](https://github.com/vxpipe/vxpipe/pull/100) [#105](https://github.com/vxpipe/vxpipe/pull/105) [#107](https://github.com/vxpipe/vxpipe/pull/107)
- Fish Live 3 uses the Flow’s caller speech-to-text model to trigger replies.
  Test a saved draft in the Dialer and publish it when you’re ready to
  switch new calls. Embedded and trusted Gateway calls use the selection
  immediately. Existing calls keep their original model.
  [#93](https://github.com/vxpipe/vxpipe/pull/93) [#95](https://github.com/vxpipe/vxpipe/pull/95) [#101](https://github.com/vxpipe/vxpipe/pull/101)
- Flow validation groups missing models by editable field and lists the agents
  that require caller recognition, including transfer and fallback destinations.
  The publish command reports every current validation issue with its field path.
  [#89](https://github.com/vxpipe/vxpipe/pull/89) [#95](https://github.com/vxpipe/vxpipe/pull/95)
- The handbook publishes automatically with stable GitHub releases. Use
  **Actions → Publish documentation → Run workflow** to publish corrections
  between releases without running application CI.
  [#64](https://github.com/vxpipe/vxpipe/pull/64)
- Use `morse_code` as the provider for built-in Morse speech in test Flows.
  The model remains `morse`. Existing Flows open with the new provider ID.
  Remote speech still uses `morse_code_api`.
  [#54](https://github.com/vxpipe/vxpipe/pull/54)
- Configure the language model with `defaults.capabilities.llm` or override it
  for one agent with `participants.<agent>.capabilities.llm`. Provider discovery
  and validation use the same `llm` key.
  [#23](https://github.com/vxpipe/vxpipe/pull/23)

### Fixed

- Private phone transfers no longer report a transcription cleanup failure
  when the recognizer finishes shutting down within the existing deadline
  after its controller exits.
  [#134](https://github.com/vxpipe/vxpipe/pull/134)
- Google text-to-speech now discards audio from rejected requests, including
  responses that report a quota limit.
  [#130](https://github.com/vxpipe/vxpipe/pull/130)
- Agents can speak a long approved sentence across several synthesis requests
  in one speech session. If a caller interrupts, Vxpipe cancels the unsent
  parts and keeps confirmed speech in conversation history.
  [#125](https://github.com/vxpipe/vxpipe/pull/125)
- Callers and staff using remote transcription can connect once per person,
  including during a private transfer. Disconnect the original session before
  reconnecting, even from a listen-only client. This prevents duplicate
  transcription and keeps the first connection active.
  [#116](https://github.com/vxpipe/vxpipe/pull/116)
- Mistral Voxtral keeps the same speech connection when a caller interrupts.
  Playback stops immediately and the next reply starts without a new handshake.
  [#111](https://github.com/vxpipe/vxpipe/pull/111)
- A caller now receives one notification when a voice agent and its
  text-to-speech process stop together, regardless of which exits first.
  [#108](https://github.com/vxpipe/vxpipe/pull/108)
- New flows only offer or select MorseCode Local and MorseCode API when
  [Enable MorseCode provider](docs/en/usage/operations.md#morsecode-api-provider)
  is on. Existing selections stay saved when you turn it off.
  [#131](https://github.com/vxpipe/vxpipe/pull/131)
- Inputs, selectors and voice previews in Call settings and participant
  settings now use the same resting border color in both themes.
  [#108](https://github.com/vxpipe/vxpipe/pull/108)
- A transfer that changes transcription permissions closes the old speech
  connection before opening its replacement. Transcription can pause during
  the switch. If the transfer is cancelled, recognition restarts under the
  original permissions.
  [#117](https://github.com/vxpipe/vxpipe/pull/117)
- Sarvam Bulbul keeps one speech connection across replies. When the caller
  interrupts, the agent discards the leftover audio before speaking again.
  If Sarvam takes more than five seconds to finish that audio, the speech
  session ends.
  [#112](https://github.com/vxpipe/vxpipe/pull/112)
- If a [Dialer test call](docs/en/usage/flows/index.md#test-an-incoming-draft)
  expires just as a phone hangup starts, the Dialer gives the pending
  request up to one second to finish without sending a second one.
  [#102](https://github.com/vxpipe/vxpipe/pull/102)
- A speech provider that rejects initialization now reports
  [a startup failure](docs/en/development/speech-runtime.md#ownership-and-startup)
  even when its session stops immediately.
  [#102](https://github.com/vxpipe/vxpipe/pull/102)
- Gemini Transcribe Live finishes the caller’s current turn and closes the
  expiring connection before opening the next one. It buffers up to two
  seconds of new audio during renewal. If the replacement fails or the
  buffer fills beyond its limit, transcription stops.
  [#113](https://github.com/vxpipe/vxpipe/pull/113)
- A call can now [finish starting](docs/en/development/call-runtime.md#readiness)
  when its readiness confirmation takes longer than one second. The original
  startup deadline still applies. After a keypad transfer, staff see the
  call become active only once caller input opens.
  [#103](https://github.com/vxpipe/vxpipe/pull/103)
- Fish Audio S2.1-Pro keeps the same speech connection between phrases.
  When the caller interrupts, the agent discards the remaining audio and
  waits for completion before starting another phrase. If completion takes
  longer than five seconds, the speech session ends.
  [#115](https://github.com/vxpipe/vxpipe/pull/115)
- MiniMax speech now uses one connection throughout the call. After a
  caller interrupts, the agent waits for MiniMax to confirm cancellation
  and finish the earlier request before speaking again.
  [#114](https://github.com/vxpipe/vxpipe/pull/114)
- The [flow editor](docs/en/usage/flows/index.md) flags repeated JSON keys
  and shows the line to correct before saving. Two identical entries for
  the same agent can no longer collapse into one without a warning.
  [#105](https://github.com/vxpipe/vxpipe/pull/105)
- A service connection keeps an API key entered as soon as the form opens.
  You can test or save it without having to enter it twice.
  [#99](https://github.com/vxpipe/vxpipe/pull/99)
- Interrupting a speech agent as playback finishes now preserves the
  [confirmed local playback time](docs/en/development/speech-runtime.md#output-credit-and-settlement)
  for that listener. A final 20 ms packet can still count when its
  completion arrives just before the interruption.
  [#97](https://github.com/vxpipe/vxpipe/pull/97)
- The flow editor keeps your edits if a save returns the wrong revision.
  The Dialer and private previews reject a draft replaced during preparation.
  The Dialer also checks your login again before starting audio.
  [#104](https://github.com/vxpipe/vxpipe/pull/104)
- Publishing a saved Flow rechecks its required models. A draft saved before a
  speech-to-text model became mandatory stays unpublished until you select one.
  [#92](https://github.com/vxpipe/vxpipe/pull/92) [#101](https://github.com/vxpipe/vxpipe/pull/101)
- Starting a call during a Flow update can no longer combine a route from
  one publication with settings from another. Retrying with the same
  idempotency key keeps any call that was already created.
  [#92](https://github.com/vxpipe/vxpipe/pull/92)
- A failed save or publish keeps unrelated errors visible. For example, changing
  a phone's ring time leaves a caller ID inventory error in place until the
  number changes or a server check clears it.
  [#91](https://github.com/vxpipe/vxpipe/pull/91)
- Morse speech agents using external or hybrid turn detection can transfer
  callers between turns and resume the conversation if the destination
  is unavailable.
  [#90](https://github.com/vxpipe/vxpipe/pull/90)
- When caller speech-to-text connects midway through a transfer,
  Vxpipe rechecks the microphone so the call can reach the new agent or
  return to the original agent if the destination is unavailable.
  [#99](https://github.com/vxpipe/vxpipe/pull/99) [#101](https://github.com/vxpipe/vxpipe/pull/101)
- A new agent can hear the caller while the previous speech agent finishes
  its transfer. Calls stay connected when the previous agent shuts down.
  [#90](https://github.com/vxpipe/vxpipe/pull/90)
- Callers can keep speaking when recording permissions change or the last
  transcript recipient leaves, including after a transfer from a speech agent.
  [#90](https://github.com/vxpipe/vxpipe/pull/90)
- Transfers to staff and agents now wait for the caller's microphone to
  reconnect before reporting success.
  [#90](https://github.com/vxpipe/vxpipe/pull/90)
- Calls can resume after a transfer to a speech agent that handles turn
  detection itself, even when the optional caller speech-to-text model is idle or
  has stopped sending transcripts.
  [#90](https://github.com/vxpipe/vxpipe/pull/90) [#101](https://github.com/vxpipe/vxpipe/pull/101)
- A question queued during a greeting can no longer reach a replacement
  agent or a new caller connection.
  [#90](https://github.com/vxpipe/vxpipe/pull/90)
- If caller speech-to-text restarts during a turn, agents that use it to
  detect turn boundaries can hear the repeated question.
  [#101](https://github.com/vxpipe/vxpipe/pull/101)
- When audio output fails, Vxpipe alerts the connection and shuts down the
  affected playback workers without waiting for a crash report.
  [#87](https://github.com/vxpipe/vxpipe/pull/87)
- SIP calls can retain short sounds when the previous audio delivery has
  already finished at playout time. Speech recognition also needs fewer
  internal messages to accept each audio frame under load.
  [#86](https://github.com/vxpipe/vxpipe/pull/86)
- When a late answer first identifies a cancelled phone call, Vxpipe sends
  one hangup request and preserves retries for unconfirmed hangups.
  [ef703b5](https://github.com/vxpipe/vxpipe/commit/ef703b54531f329543f2382f89febda4197e9988) [related #102](https://github.com/vxpipe/vxpipe/pull/102)
- Retry a flow’s first save after a lost response without creating a duplicate
  flow. The editor keeps newer edits and saves them against the recovered draft.
  [7274c6b](https://github.com/vxpipe/vxpipe/commit/7274c6bedcf0868b3b2b2968cbfbeca5897a5b06) [related #104](https://github.com/vxpipe/vxpipe/pull/104)
- A caller can interrupt a pending lookup without ending the call if the
  agent restarts after the interrupted turn was already settled.
  [#80](https://github.com/vxpipe/vxpipe/pull/80)
- Normal call shutdown no longer reports the room mixer or transcript router
  as a failed media policy enforcer. Losing either during a call still ends it.
  [#80](https://github.com/vxpipe/vxpipe/pull/80)
- Provider failure and first-audio events identify built-in Morse sessions
  as `morse`. Remote Morse sessions keep the `morse_code_api` label.
  [#76](https://github.com/vxpipe/vxpipe/pull/76)
- Recognition failures report the selected provider when a validated
  conversation cannot reserve its initial speech session.
  [#76](https://github.com/vxpipe/vxpipe/pull/76)
- When room audio fails, the connection can start closing immediately even
  if telemetry or logging is slow.
  [#58](https://github.com/vxpipe/vxpipe/pull/58)
- Recognition sessions verify that connection settings match the prepared
  model and account, even when two tenants use the same key. This covers
  AssemblyAI, Cartesia, ElevenLabs, Fish Audio, Google, Inworld, Mistral,
  MorseCode API, Sarvam and Soniox.
  [#50](https://github.com/vxpipe/vxpipe/pull/50) [#51](https://github.com/vxpipe/vxpipe/pull/51) [#52](https://github.com/vxpipe/vxpipe/pull/52)
- Vxpipe now acknowledges an incoming hangup that arrives just after call
  admission was cancelled, even while the room is shutting down.
  [#46](https://github.com/vxpipe/vxpipe/pull/46)
- Deepgram Flux usage keeps completed audio windows even when local voice
  detection ends the turn first or the recognizer disconnects. Replayed
  and overlapping windows no longer inflate the reported duration.
  [#45](https://github.com/vxpipe/vxpipe/pull/45)
- Billing lookups keep the final speech recognition outcome when a session
  ends in the same millisecond it starts or completes a turn.
  [#33](https://github.com/vxpipe/vxpipe/pull/33)
- Speech recognition disconnects now identify the selected provider in
  failure telemetry with voice activity detection on or off. If a session
  ends before audio arrives, both usage records keep the ID the recognizer
  supplied at connection. This includes ElevenLabs Scribe and the MorseCode
  API when the caller disconnects or hangs up. Recovery reports a disconnected
  recognizer once even when its replacement succeeds.
  [#30](https://github.com/vxpipe/vxpipe/pull/30) [#34](https://github.com/vxpipe/vxpipe/pull/34) [#79](https://github.com/vxpipe/vxpipe/pull/79)
- With local voice activity detection, an empty result between turns no
  longer adds its duration or request ID to the next turn.
  [#30](https://github.com/vxpipe/vxpipe/pull/30)
- Billing skips a speech recognition attempt when the recognizer supplies
  conflicting request IDs, even if it later repeats the first ID.
  [#35](https://github.com/vxpipe/vxpipe/pull/35)
- The Railway release job now fails if the published template uses `latest`
  or a different version. It shows the template owner which Docker image
  to set for new installations.
  [#29](https://github.com/vxpipe/vxpipe/pull/29)
- Usage records now include a recognizer that acknowledged the request and
  disconnected while local voice activity detection was still loading.
  [#36](https://github.com/vxpipe/vxpipe/pull/36)
- The first MCP flow validation after a restart no longer spends its
  timeout loading the bundled language model catalog. VxPipe prepares
  the catalog during startup.
  [#28](https://github.com/vxpipe/vxpipe/pull/28)
- Speech recognition usage now closes when a caller disconnects or the
  whole call ends. Completed turns keep their measured amounts once, and
  unused acknowledged requests are cancelled without adding amounts.
  [#48](https://github.com/vxpipe/vxpipe/pull/48)
- GPT-Live can finish a reply while the call saves conversation history
  or waits for a mute acknowledgment during a transfer.
  [#27](https://github.com/vxpipe/vxpipe/pull/27)
- Phone recordings keep the last confirmed speech frame when a call ends
  immediately after playback. A late playback timer no longer inserts a
  silent frame into continuous speech.
  [#25](https://github.com/vxpipe/vxpipe/pull/25)
- Recordings keep a single copy of shared speech and wait sounds when
  listeners join at different times or their playback clocks drift apart.
  [#26](https://github.com/vxpipe/vxpipe/pull/26)

### Removed

- Call startup now rejects pre-release speech-to-text plans missing the
  compiled `vad` field. Flows can still omit `vad` and default to `false`.
  [#31](https://github.com/vxpipe/vxpipe/pull/31)

## 0.8.3 - 2026-12-27

### Fixed

- Integration names now line up with their icons when a listing has no
  description or capability tags.
  [#22](https://github.com/vxpipe/vxpipe/pull/22)
- MCP connection dialogs group server URLs, credentials and setup instructions
  with their labels. Long addresses wrap on narrow screens, and bearer token
  fields show their label once.
  [#22](https://github.com/vxpipe/vxpipe/pull/22)

## 0.8.2 - 2026-12-25

### Changed

- The Railway template now has one setup guide covering first-account creation and key backup. The installation guide explains how to set optional CPU and memory limits and verify a restore.
  [#20](https://github.com/vxpipe/vxpipe/pull/20)
- After a stable image release, GitHub Actions can refresh the published Railway overview when the template points to that release. The template owner still sets the image tag in Railway.
  [#20](https://github.com/vxpipe/vxpipe/pull/20)

## 0.8.1 - 2026-12-25

### Changed

- The integrations page shows logos from VxPipe storage and uses bundled artwork or the plug icon when a logo is missing or unavailable.
  [#19](https://github.com/vxpipe/vxpipe/pull/19)
- Console now fetches integrations from `https://directory.vxpipe.com`. You can remove `VXPIPE_INTEGRATIONS_DIRECTORY_ORIGIN` from existing deployments.
  [#17](https://github.com/vxpipe/vxpipe/pull/17)
- On an empty installation, Console opens guided setup for a Demo tenant automatically. Creating a tenant by name opens the same guide for that tenant, with options to connect services or go straight to its dashboard.
  [#17](https://github.com/vxpipe/vxpipe/pull/17)
- The first-account form now labels the **Local setup proof** field **Setup token**.
  [#16](https://github.com/vxpipe/vxpipe/pull/16)

## 0.8.0 - 2026-12-25

### Added

- Use one `VXPIPE_ENCRYPTION_KEY` to protect the data keys stored in PostgreSQL.
  Use [`bin/keys`](docs/en/usage/operations.md#rotate-data-keys) in the image
  to verify stored credentials, rotate data keys and retire unused ones.
  Back up the key separately from PostgreSQL. Fresh development checkouts
  generate it once during `bin/setup`.
  [#13](https://github.com/vxpipe/vxpipe/pull/13) [#14](https://github.com/vxpipe/vxpipe/pull/14)
- Build the [VxPipe Docker image](docs/en/development/local-development.md#build-the-docker-image)
  from a clean checkout with Docker. Run it as a non-root user with a read-only
  root filesystem and writable `/tmp`. The image includes Console assets, native
  speech support and database migrations. Pull `ghcr.io/vxpipe/vxpipe:0.8.0`
  for this release or use `latest` to follow stable releases. For
  [Railway](docs/en/usage/install/railway.md) and other hosted deployments,
  you can use managed HTTPS ingress and store recordings and call details
  in a virtual-hosted S3 bucket.
  [#12](https://github.com/vxpipe/vxpipe/pull/12) [#13](https://github.com/vxpipe/vxpipe/pull/13)
- In Call Details, open the icon after the call ID to see recording exclusions,
  missing audio and gaps in call history together.
  [#10](https://github.com/vxpipe/vxpipe/pull/10)
- Follow active calls in Call Details with automatic updates for messages,
  transfers and tool results. Scroll up to pause following new messages.
  Connection loss hides speaker activity and switches to periodic refresh.
  [#10](https://github.com/vxpipe/vxpipe/pull/10)
- Connect a coding agent from the optional Platform MCP step in onboarding.
  Switch between Services and Platform MCP or continue without granting access.
  [#10](https://github.com/vxpipe/vxpipe/pull/10)
- Install vxpipe-flow-editor from the [skills catalogue](https://vxpipe.com/docs/skills)
  or the agent skills index. Both link to [versioned downloads](https://github.com/vxpipe/skills/releases).
  [#10](https://github.com/vxpipe/vxpipe/pull/10)
- Check integration submissions offline with
  [`bin/validate-integrations`](integrations/README.md).
  [#9](https://github.com/vxpipe/vxpipe/pull/9)
- Connect Airtable, Intercom, Make, Notion, Slack, Stripe, Supabase and Zapier
  from the [MCP directory](docs/en/usage/integrations.md#connect-an-mcp).
  Choose United States or European Union for Intercom. Listings can also ask
  for a server URL to save as a custom connection. Zendesk Bridge and Zoho CRM
  are available as previews through this setup.
  [#3](https://github.com/vxpipe/vxpipe/pull/3) [#9](https://github.com/vxpipe/vxpipe/pull/9)
- [Run the offline suite in parallel](docs/en/development/testing.md#local-checks)
  with `bin/test-parallel`. [Profile the test suite](docs/en/development/testing.md#measuring-test-time-and-overlap) with
  `bin/profile-tests` and compare test coverage and assertions with `bin/test-overlap`.
  [#4](https://github.com/vxpipe/vxpipe/pull/4) [#6](https://github.com/vxpipe/vxpipe/pull/6)
- Define an incoming staff phone with its own ring time and one optional backup in a flow.
  The caller stays on hold while the primary ring stops and the backup connects.
  Outgoing SIP calls send a silent frame on answer to open the return audio path.
  When a staff phone answers automatically, VxPipe holds the start of the greeting until the call is ready.
  Start a phone-only flow without setting up a language model when a phone service is connected.
  A caller held until hangup no longer makes a playable recording appear incomplete.
  Call Details shows when the phone was busy, went unanswered, declined the call or failed to connect.
  [#1](https://github.com/vxpipe/vxpipe/pull/1) [#2](https://github.com/vxpipe/vxpipe/pull/2)
- Let VxPipe [retry a timed-out data request](docs/en/usage/flows/in-call-data-requests.md#choose-who-retries)
  after the agent explains the retry and the caller has a second to interrupt.
  The editor enables this for new data requests. Existing flows keep their
  current behavior. A repeated delivery of the same notice cannot restart
  a finished retry.
  [01ece6b](https://github.com/vxpipe/vxpipe/commit/01ece6b9801cf1a81d6ccb74fa2357331baceb8f) [release #12](https://github.com/vxpipe/vxpipe/pull/12)
- Play recordings in [Call details](docs/en/usage/call-details.md#recording-and-published-details)
  at speeds from 0.75× to 2×. Select a spoken line’s timestamp to jump to
  its audio, including an opening that starts on the first recorded frame.
  [2cdce3f](https://github.com/vxpipe/vxpipe/commit/2cdce3f0533e2a72bdf7e8af310c6db4e0b3a8c6) [release #12](https://github.com/vxpipe/vxpipe/pull/12)
- Check a draft with `validate_flow` through
  [Platform MCP](docs/en/usage/platform-mcp.md#check-a-draft-before-saving)
  without saving the flow or placing a call.
  [7c68724](https://github.com/vxpipe/vxpipe/commit/7c6872459597fef042c38d84bcd2068274cfc806) [release #12](https://github.com/vxpipe/vxpipe/pull/12)
- Connect [custom MCP servers](docs/en/usage/integrations.md#connect-an-mcp)
  with browser-based OAuth. Tenants can use a shared platform account or
  connect their own.
  [45b2811](https://github.com/vxpipe/vxpipe/commit/45b2811f179fced69ca3ab0753ac2ef36ca927f1) [release #12](https://github.com/vxpipe/vxpipe/pull/12)

### Changed

- **Breaking** VxPipe no longer accepts `VXPIPE_CREDENTIAL_KEY_ID` or
  `VXPIPE_CREDENTIAL_KEYS`. There is no automatic migration for databases
  using the old keyring. A new `VXPIPE_ENCRYPTION_KEY` cannot recover those
  credentials. Keep the original installation, keys and a matching database
  backup until you have verified a separate migration.
  [#13](https://github.com/vxpipe/vxpipe/pull/13) [#14](https://github.com/vxpipe/vxpipe/pull/14)
- Fresh production installations require `VXPIPE_SETUP_TOKEN` to create the
  first Superadmin. Remove it after setup.
  [#13](https://github.com/vxpipe/vxpipe/pull/13)
- **Breaking** Send the JSON flow definition as `flow_definition` in HTTP
  requests and read it from `flow.flow_definition` in detail responses.
  `mix vxpipe.flow.show` also returns `flow_definition`. HTTP rejects the old
  `source` field. Platform MCP already uses `flow_definition`. Flow IDs,
  revisions and the portable document schema are unchanged.
  [#11](https://github.com/vxpipe/vxpipe/pull/11)
- Incoming flows now reject dialed or transfer-only staff as the first handler
  during validation. Select an agent or a human configured to receive new calls.
  Transfers to dialed staff still work.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- The [flow editor skill](https://github.com/vxpipe/skills/tree/main/skills/vxpipe-flow-editor) now explains
  how to separate lookup consent from a transfer, verify a retry and confirm
  that a call has a playable recording.
  [#10](https://github.com/vxpipe/vxpipe/pull/10)
- The [flow editor](docs/en/usage/flows/telephony-and-models.md) now uses the
  same searchable connection dropdown for callers, callees and transfer
  destinations, whether or not Asterisk is configured.
  [34bc899](https://github.com/vxpipe/vxpipe/commit/34bc899c3d48788d0fa3c61f0a7cd2909bea6ace) [release #12](https://github.com/vxpipe/vxpipe/pull/12)

### Fixed

- New VxPipe versions can browse compatible integrations without waiting for
  the directory to register each release.
  [#12](https://github.com/vxpipe/vxpipe/pull/12)
- MCP clients now see the installed VxPipe version when they connect.
  [#12](https://github.com/vxpipe/vxpipe/pull/12)
- A completed transfer no longer prompts the departing desk to reply.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- When a caller presses a transfer key during a greeting, the desk
  can now explain a refusal and answer the next question.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- Native transfer checks wait briefly for the current caller’s permitted
  final words when the request arrives before transcription finishes.
  A newer turn invalidates approval for the earlier request.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- After asking a caller to wait for a single blocking lookup, an LLM desk
  without guardrails can answer when the result arrives. The follow-up
  cannot call another tool.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- A speech-to-speech lookup proposed mid-sentence waits for the caller’s
  final transcript and turn end before reserving a request, including
  calls with a separate speech recognizer. If the agent has already
  started speaking, the lookup waits for that audio to finish. An
  interruption cancels the pending proposal.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- Keypad transfers wait for approval before playing hold audio. Blocked
  transfers skip the connection beep. The original desk can tell the
  caller it is still available without automatically retrying.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- Call Details restores retained caller lines from completed native speech
  turns and links native replies to their first recorded frames.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- The room recording follows the caller across reconnects and leaves out
  joining music played only to staff.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- Call Details shows “Recorded with exclusions” when recording policy
  suppressed audio. Confirmed capture failures take priority and remaining
  audio stays playable.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- Call details retain whether the remote party, agent, API or duration limit ended
  the call when the room reports that outcome.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- Speech-to-speech agents allow up to five seconds for audio already in
  progress to finish before ending a call. Callers can still hang up immediately.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- Approved greetings and hold lines can play even when the agent cannot
  read its own transcript. Blocked speech stays silent.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- A caller no longer waits alone after the last connected staff phone hangs up.
  Active transfers continue, and ending the call cancels outstanding invitations.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- SIP keypad presses now reach menu and in-call actions. Repeated packets for
  the same press trigger only one action.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- Distinguish turn checks in the flow editor, explain how to replace an invalid
  call handler and flag unsupported speech recovery on Asterisk.
  [#1](https://github.com/vxpipe/vxpipe/pull/1)
- [Call recordings](docs/en/usage/call-details.md#recording-and-published-details)
  now include the last moments of speech buffered when a call ends. A goodbye
  could previously be cut off mid-word. Call Details distinguishes known
  recording exclusions from incomplete audio when coverage is available.
  [0fa9383](https://github.com/vxpipe/vxpipe/commit/0fa9383459e02b6eafc5c60b7be9a1462d107510) [#1](https://github.com/vxpipe/vxpipe/pull/1)
- Asterisk and SIP calls now start with the configured recording service.
  Saving or publishing a flow warns when new calls cannot be recorded,
  even if older recordings are still available.
  [4d61711](https://github.com/vxpipe/vxpipe/commit/4d6171126c5527e7066576e30dfeeb5a640c44fe) [release #12](https://github.com/vxpipe/vxpipe/pull/12)
- [Data requests](docs/en/usage/flows/in-call-data-requests.md) now give
  LLM agents a separate turn for the wait announcement. A spoken offer
  cannot start a lookup in the same response, and duplicate requests
  no longer prompt repeated announcements over the wait music.
  [ef43e12](https://github.com/vxpipe/vxpipe/commit/ef43e125260f10ec18c3996fb56f674db22b333e) [release #12](https://github.com/vxpipe/vxpipe/pull/12)
- A spoken sentence after a short pause in the same agent turn now keeps
  its [playback link](docs/en/usage/call-details.md#recording-and-published-details)
  when the first recorded frame starts just after the speech event.
  [526ae1e](https://github.com/vxpipe/vxpipe/commit/526ae1e16f8454f03dd1eda78beb775b68653e39) [release #12](https://github.com/vxpipe/vxpipe/pull/12)

### Removed

- The `POST /api/onboarding/demo-tenant/samples` endpoint for installing
  sample flows has been removed. Existing flows require no changes.
  [3d0cf0a](https://github.com/vxpipe/vxpipe/commit/3d0cf0a5eca481611ebf91522e99c3f11d6c3208) [release #12](https://github.com/vxpipe/vxpipe/pull/12)
