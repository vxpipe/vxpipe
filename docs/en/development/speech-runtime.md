---
title: Speech and media runtime
description: Owned semantic sessions, bounded audio, turn evidence and safe interruption.
sidebar:
  order: 4
---

Speech integrations expose semantic behavior through
[`Speech`](../../../apps/vxpipe_call_engine/lib/vxpipe/call_engine/speech), not a
socket-shaped public API. A provider can use a persistent connection, bounded
request worker or local inference. The common runtime owns admission, policy,
credit, cancellation and publication.

## Ownership and startup

Each participant has a `ParticipantCapabilitySupervisor` beneath its
`ParticipantSupervisor`. It starts temporary speech trees. Retiring the
participant stops those trees. A speech worker failure does not by itself
restart the participant.

If a bound speech provider explicitly rejects initialization, the session
closes with `:initialization_failed` even if its supervisor stops immediately.
Startup ends when the speech channel confirms that the provider started.
A queued event alone cannot establish that. After confirmation, the same
exit reason counts as a session failure. The session owner receives only
one close notification.

Delayed starts and cancellations carry the participant generation that
authorized them. A new attachment also gets its own token, even when the
subscriber reconnects with the same ID. The [Call Engine laws](testing.md#formal-verification)
check these boundaries, transfer ownership and release before retirement.

| Speech tree | Lifetime owner |
| --- | --- |
| Connection STT and media ingress | The human on that connection. Detaching a connection stops only its own pair. |
| Conversational TTS | The agent whose voice is speaking. |
| Private briefing TTS and destination STT | The prepared human destination. The same STT continues after handoff. |
| Native STS, tools and MCP sessions | The agent, even when the caller's connection carries both audio directions. |
| Opening TTS and playback | Entry's dedicated `Entry.CapabilitySupervisor`. |

A human using remote STT can attach one connection at a time. The room
allocates speech at attachment, including for listen-only clients. A second
attachment returns `stt_source_already_attached` even during startup or
private transfer preparation. Wait for the original connection to detach
before reconnecting. Different participants may use the same credentials.
Local Morse recognition and participants without STT keep their existing
attachment rules.

A transfer prepares the destination in its final subtree before admitting it.
A successful handoff changes media authority without moving processes. When an
STS agent requests a transfer, the room keeps the source subtree until the
tool completion is acknowledged. Replacing the same agent's input origin
replaces only the STS allocation.

When a permission change requires a new human recognizer, the capability
first waits for the old speech tree to stop. It drops the unfinished turn
and holds recognition while preparing the replacement. Audio from this gap
is never replayed. Only the adopted session receives new audio. An unrelated
policy update keeps the existing connection. A denial takes effect on commit.

On cancellation or expiry, the capability closes the candidate before
restarting recognition with the installed permissions and a fresh generation.
If shutdown cannot be confirmed within the deadline, the capability stops
without opening another connection.

A live speech controller can cancel a queued admission before it creates a
session tree. If the controller exits during cleanup, Vxpipe waits for the
specific session tree to stop. When no tree is registered at that point,
Vxpipe waits for the original sessions supervisor to stop. Both paths use the
time left on the same close deadline. An explicit timeout or ownership
rejection still fails the close.

The room still controls admission, policy and publication. An allocation handle
identifies the room incarnation, purpose, generation and control identity.
Its event consumer and temporary preparation lease can differ from its lifetime
owner.

Shared ancestors start lightweight children only. Credential resolution, network
startup, inference and synthesis run in owned, bounded workers. A slow allocation
must not serialize another room's startup. Registries hold handles, while caches
hold data; neither retains provider execution after its owner ends.

Sessions persist across ordinary turns where the adapter's contract supports it.
They do not create a new transport for each sentence. Provider-required per-request
HTTP behavior, such as the selected Google TTS path, stays explicit in the adapter.
Connection persistence never overrides a privacy reset or retirement requirement.

## Semantic contracts

| Kind | Common contract |
| --- | --- |
| STT | Bounded audio admission; cumulative transcript revisions; an explicit conversational endpoint authority. |
| TTS | Bounded complete-text requests; credited audio; submission, generation terminal and cancellation evidence. |
| STS | Bidirectional model session; independently admitted input/output; caller/agent turn evidence and semantic tool-result delivery. |

`configure/1` is pure and returns public descriptors. Models, audio formats,
readiness, endpointing, usage identity and supported operations are declared.
Private initialization owns credentials and I/O. Provider wire IDs stay private;
the room creates public turn/command identities.

## Input and caller turns

When a Flow omits `speech_to_text.vad`, the compiler records `false`. Human STT
then starts on the first nonempty transcript and ends on the recognizer's
endpoint. Provider onset hints alone cannot bypass the default. Empty
transcripts do not create model input.

Both settings use `ConversationalSTT`. A compiled selection must contain a
boolean `vad` field. Scribe uses continuous provider VAD commits in both modes,
independently of local voice activity detection.

`speech_to_text.vad: true` makes allocation-owned Silero the authority for both
boundaries through `Speech.LocalTurnEnd`, following Pipecat's speech-timeout stop
strategy. Recognizer turns become segments of one canonical turn, and their ends
never end it. After Silero's 512 ms offset, a 300 ms resume window runs; speech
resuming cancels it. When it elapses, already-final text ends the turn
immediately. Otherwise recognizers that declare `turn_finalize?` receive
`input_activity(:ended)` through the ordered input slot (Scribe commit, Flux
`ForceEndTurn`, Gemini `audioStreamEnd`), and a bounded 1 s wait follows. A final
during that wait ends the turn; on expiry the turn ends with the latest text,
which may be empty. Text without a local onset opens a turn that closes the same
way. The outer descriptor and every turn end declare `local_gap`; eager and resume
marks are not forwarded. Turn ends carry the summed provider-reported duration
and latest request identity of their segments for caller usage.

Conversational STT declares `provider_semantic`, `provider_gap`, `local_gap` or
an explicitly supported `inferred_gap`. A recognition segment is not necessarily
a conversational turn. Continuous Scribe requests provider silence keepalives and
settles committed text on an empty keepalive with no outstanding draft. This is
`provider_gap` evidence, not semantic completion. It adds no local endpoint timer;
the provider's silence detection, processing and keepalive cadence still affect
latency. Forced long-input commits accumulate until that boundary. A pending
draft retains its bounded flush/deadline handling. Manual/local-detector endpoint
policies are separate and retain their waits. Final-only input publishes start,
text and end in order.

ElevenLabs Scribe v2 Realtime (`scribe_v2_realtime`) and Scribe v3 Live
(`scribe_v3_live`) share the same Scribe session, transport and transcript codec.
The socket validates any echoed model against the selected configuration. Both
use 16 kHz mono PCM and the existing manual/VAD commit modes. V3's additional
`turn_probability` metadata does not change endpoint authority: Vxpipe does not
request `turn_prediction` or interpret a partial's probability as a completed
turn. This keeps model selection independent of turn-policy changes. The
[ElevenLabs realtime reference](https://elevenlabs.io/docs/api-reference/speech-to-text/v-1-speech-to-text-realtime)
and [commit-strategy guide](https://elevenlabs.io/docs/eleven-api/guides/how-to/speech-to-text/realtime/transcripts-and-commit-strategies)
define the shared protocol and optional V3 behavior.

Human-STT and STS microphone paths have separate bounded queues, conversion
state and delivery credit. One consumer's overload cannot grow or stall the
other queue. Only authorized source frames feed STS, not the mixed room output.
Source connection, input epoch and permission intervals accompany evidence.

When STS owns caller transcripts, genuine onset and semantic end establish the
public turn; text alone cannot invent boundaries. Delayed finals retain their
original association. When human STT is selected, it owns that publication path.
Transcript source and the controller that triggers an STS response are separate
choices.

## Passive latency observation

The optional room diagnostics service observes accepted human STT inputs. Source
identity includes the room incarnation, participant, connection/source epoch and
STT allocation. Local operational Silero contributes existing inference evidence;
without it, one passive detector state belongs to each accepted STT stream.
Provider endpointing remains a separate landmark and never substitutes for local
acoustic boundaries. Native speech-to-speech-only sources and agent output are
outside this path; human STT that drives an STS controller is still eligible.
Automatic attachment currently additionally requires an acknowledged
`scribe_v2_realtime` profile that passes Scribe validation for provider `:vad`
commit strategy with no missing required fields. `RoomService.accept_discovery/2`
rejects other/manual/unacknowledged profiles as `:profile_unavailable`; this is a
runtime restriction, not just a pending live-validation claim. Local operational
Silero can be off or on within that supported profile.

`RoomIncarnationSupervisor` owns a temporary, non-significant diagnostics subtree.
Its service reconciles room-local sources and owns source workers; node-wide
admission, model loading, inference and Calls persistence remain bounded shared
infrastructure. Engine resolves the injected node port without depending on Calls.
Neither diagnostic readiness nor persistence is a room admission requirement.
Failure or exhaustion of the diagnostic subtree leaves the call running with
missing or incomplete diagnostic evidence.

Authority uses STT allocation generation and the source's STT/audio-input policy
intervals. An unrelated policy revision or response-agent transfer preserves
observation when those inputs survive. Actual source/STT replacement, revocation,
clock discontinuity or local VAD mode change fences the old work. Source snapshots
without interval evidence retain the conservative global-revision fence. Do not
remove policy checks to preserve continuity.

A source can produce multiple acoustic segments within one canonical turn.
Bounded per-turn and per-run unattached segment records preserve omission counts.
Fallback recurrent state continues across provider settlements; operational reuse
preserves its existing resets and reports resulting gaps. Late local confirmation
can revise an earlier turn without moving it to a newer source epoch. Response
landmarks require matching canonical input/output identities; absent or tool-only
responses do not prevent an input timing row.

Calls owns diagnostic records and authorized reads; Persistence owns storage.
Writes use a separate bounded, asynchronous handoff and finite drain. A writer
crash can leave a durable running header: read-time stale-heartbeat coverage marks
it unconfirmed rather than fabricating terminal evidence. Accepted historical
summaries may persist after capture stops. Diagnostics stores no raw PCM or
transcript text, and its records cascade with call deletion.

See [operator interpretation](../usage/call-details.md#passive-latency-diagnostics),
[resource limits and authority rules](https://github.com/HashNuke/notes/blob/main/vxpipe/docs/design/latency-diagnostics-runtime-limits.md)
and the [measurement plan](https://github.com/HashNuke/notes/blob/main/vxpipe/docs/design/latency-diagnostics-measurement-plan.md).
In-process dirty-scheduler inference does not isolate native crashes or establish
CPU/RSS overhead. Source-level deadlines fence results; they cannot prove a native
job has stopped before its process exits.

Focused deterministic checks live in Engine's `test/vxpipe/call_engine/diagnostics`,
Calls' `test/vxpipe/calls/diagnostics`, and Console's
`test/integration/configured_latency_diagnostics_test.exs`. Run focused tests from
the owning child application while iterating. Configured fixtures use local
provider transports; they are not live-provider acceptance. The
[milestone](https://github.com/HashNuke/notes/blob/main/vxpipe/milestones/passive-call-latency-diagnostics.md)
separately requires labelled acoustic accuracy, paired on/off load, Scribe/browser
acceptance and final umbrella gates. No live Telnyx tests belong to this milestone.

## Output credit and settlement

Generation, local playback and remote hearing are different facts. Audio delivery
uses bounded chunks and exact credit; unbounded mailbox enqueue is not successful
admission. The provider remains responsive to close/cancel while credit is held.

For STS, the consumer calls `Session.admit_output/2` after policy checks. The
returned output handle has a fresh engine reference even if the provider reuses
a turn ID. There is one credited output slot. Releasing it requires both
generation and local playback to finish. Played duration cannot exceed
credited PCM duration.

For native agent text, the slot also waits for transcript settlement.
The provider declares whether an explicit final or the generation boundary
settles the transcript. Partial text stays pending until that boundary,
even after audio has drained.

Smallest.ai Hydra provides no native text. The caller needs a recognizer.
On the [agent](../usage/flows/telephony-and-models.md#agent-transcripts),
leave **Speech to text** unconfigured to omit agent transcripts or select a
compatible streaming model. Inheritance copies the caller’s selection into
a separate recognition session without VAD. Hydra determines turns and cuts.
The room validates enabled selections before accepting media and starts
recognition only when an authorized recipient, saved transcript or conversation
history needs the words.

Independent recognition leaves the playback slot free for the next reply.
Voxtral Realtime 3.1 opens a connection when authorized output starts.
It sends only confirmed playback, then flushes the played range on completion
or interruption. One job at a time owns the connection. Up to two following
replies can wait in order. A lost acknowledgement leaves a transcript gap.
The next authorized reply can open a fresh connection without replaying audio.
Holds and permission changes retire the affected connection.

Saved Voxtral 3.0 selections end input per reply. Two workers can run
concurrently and a third streamed reply can wait for a worker.
For [buffered clips](speech-to-text-integration-checklist.md#recognize-a-finite-clip)
the limit is two pending replies with five seconds each including queue time.
Beyond these bounds the room records a capacity gap and keeps playing.

Upgrade the database and all call workers before publishing these settings.
Earlier readers lack the disabled source and explicit inheritance options.
The database guard prevents old writers from dropping pinned transcript sources.
Finish upgrading all workers before publishing any Flow with Voxtral 3.1.
Before rolling back to workers that only support 3.0, republish affected
Flows with 3.0 and drain calls using 3.1.

For interrupted speech, use the local receipt for the same listener and
output. If an interruption races a completed 20 ms packet, the packet still
counts when its completion was confirmed. A successful queue operation or a
clear acknowledgement alone gives no playback duration.

When testing agent speech-to-text, retain only the agent’s converted
PCM sent to the listener before mixing. At 16 kHz, a 2 s receipt for 10 s
of audio selects the first 32,000 mono samples. Exclude padding and keep the
resampler tail only if it played. Discard clips with missing frames, an
unknown receipt, a restarted playback clock or changed permissions. This
measures local playback. It cannot confirm what a person heard over the
network.

For a streaming recognizer, a cumulative sink acknowledgement releases
only newly played samples to one supervised session per reply. A speech
model can finish generating while playback continues. Finish recognition
on the final playback receipt or an interruption. Only a matching terminal
and the exact accepted sample count can publish text. Capture is bounded
to 30 seconds of audio within a 35-second deadline, with at most five
seconds left to settle after playback. With agent text disabled there is
no capture, recognition charge or gap event.

The room settles results in spoken order. For example, a second answer
can finish recognition first. The next model request waits for the earlier
answer to settle or expire. Only a permitted agent receives those words
in history. Saving a transcript or showing it to the caller grants no
additional access. Never substitute generated wording for missing speech
or change an already dispatched request.

A tool can let the agent finish saying goodbye. Playback and recognition
share the original five-second hangup limit. A new caller request can
invalidate the earlier goodbye. An API hangup releases media promptly. Final
usage collection waits at most 50 ms per outstanding input, within the
original deadline. Late provider reports may be missing from the totals.

An unavailable agent transcript is a private `agent_transcript_unavailable`
fact. Authorized Call Details data can identify the original activation and
command. The payload retains just a reason such as `timeout` or
`unknown_playback`. The gap has no public sequence and contributes no
words to call history. Upgrade all readers before enabling a model that
can produce gaps. Keep compatible readers for archived calls on rollback.

Room publication matches the current capability/source and output association.
Scalar sequence watermarks reject retired owner messages without an unbounded
set of old IDs. They do not replace upstream event deduplication in the adapter.

## Interruption and privacy cutover

An authenticated typed `SendText` with `run_immediately: true` interrupts older
active/queued turns in the room's logical agent-output lane. False preserves
FIFO behavior. Gateway supplies participant/connection identity; the message
payload cannot impersonate another caller.

Spoken interruption follows the selected speech controller. Provider-controlled
duplex can overlap caller and agent audio without the room imposing ordinary
barge-in behavior. Protected openings keep their separate completion gate.

Source cutover closes admission, acknowledges transport hold, retires old input,
establishes a fresh origin/epoch, arms that exact epoch and reopens. Late frames
and acknowledgements cannot cross the boundary. The telephony source gate’s admission rules have
[Lynx laws](testing.md#formal-verification).

Obsolete conversational TTS output is cancelled with its original generation,
not restamped as current. A discarded speech segment does not enter spoken
history or cancel unrelated model/tool work. Opening/private-briefing failure
retains its own stricter lifecycle behavior.

## Reconnection and context

A resumable provider session needs explicit, safe continuity evidence. Retain
provider-issued handles privately and use them only at the adapter's validated
checkpoint. Do not add history replay to a valid native resume, or invent a new
utterance by resending a transcript after uncertain audio submission.

When an adapter supports reconstruction, it must rebuild only the permitted,
committed context and preserve tool/result relationships. Unsupported or ambiguous
restoration fails explicitly. Fresh tool-result continuation carries a fresh
response context through the common API; the wire encoding stays in the provider.

## Why these boundaries matter

Global speech pools couple unrelated call latency and lifetime. Socket-connected
flags omit provider readiness. Silence timers cannot prove playback or complete
recognition. Replaying stale media or history can leak private intervals or
repeat effects. The explicit owners, evidence and bounded credit avoid those
shortcuts while keeping provider protocols local.

Use [provider conformance and native media checks](testing.md) before claiming a
new integration works. A local decoded audio test does not establish remote hearing
or hosted capacity.
