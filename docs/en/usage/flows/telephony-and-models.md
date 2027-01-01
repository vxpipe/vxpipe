---
title: Configuring telephony and models
description: Route phone numbers to a flow and choose the LLM, speech and voice models its agents use.
sidebar:
  order: 2
---

Open **Call settings → Connection** to choose how the call starts. For incoming
calls, search **Incoming connection** for WebRTC, a phone service or a configured
[Asterisk account](asterisk.md). For outgoing calls, select a phone service
under **Outgoing connection**, then choose **Number source**.

**Call settings → Models** decides how agents think and speak. Connect each
provider under [Integrations](../integrations.md) first. A flow refers to a
saved connection by name and never contains its secrets.

## Telephony

Telnyx and Twilio connect to the same call runtime used by browser participants.
Configure credentials and carrier application metadata, then publish a phone
route. A saved carrier API key alone does not route calls.

### Configure the public endpoint

Set the [Installation URL](../operations.md#installation-url) to the public HTTPS
origin. Copy the webhook URL shown for the selected service/scope into the carrier
dashboard. `TELEPHONY_HOST` can override that origin when ingress uses a separate
address. The proxy must accept WebSocket upgrades for media.

The Installation URL does not update provider dashboards. After changing it,
keep old callbacks reachable for active legs and update the provider configuration
for new calls.

### Telnyx

For the host-configured encrypted SIP option, see [Telnyx SIP trunks](sip.md).

1. Open **Telnyx** in Platform Integrations and save the API key, public key and
   Voice API application ID. Tenants can inherit this connection.
2. Open Telnyx for a tenant to override its Voice application, or its credentials
   together with an application. Editing tenant credentials clears the application
   input and requires it to be entered again. Both sections save together.
3. Copy the webhook URL under **Voice application** into Telnyx, then assign the
   incoming numbers to that application. Inherited settings use the platform URL;
   either tenant override uses the tenant URL. Select webhook API version **2** and
   enable **Call cost in webhooks** on the application (`webhook_api_version: "2"`,
   `call_cost_in_webhooks: true`). Vxpipe does not change Telnyx settings.
   See the [Telnyx application settings](https://developers.telnyx.com/api-reference/call-control-applications/update-a-call-control-application).
4. Select **Telnyx** and a number on the incoming flow's Entry connection,
   then publish it. In JSON, use `"service": "telnyx"`. The Voice API application
   ID belongs only in the Telnyx connection settings; never put an application ID
   or application name in a flow.

A tenant can use the platform connection directly without registering a separate
phone service. A tenant application override takes precedence over the platform
application; tenant credentials require their own tenant application. Application-only
changes require tenant service write permission; credential controls follow the
role's separate credential permissions.

The shared application routes each called number to its tenant and published flow. Two published flows cannot claim the same number on that application.
Explicit tenant applications are dedicated: use inheritance to share the platform
application instead of copying its ID into an override.

**Use platform default** in Credentials retains the tenant application. To inherit
both settings, reset credentials first, then the application.

Telnyx includes the application as `connection_id` in its
[webhook payload](https://developers.telnyx.com/docs/voice/programmable-voice/voice-api-webhooks). A dedicated tenant application
can still send to the platform URL if its webhook has not been updated: Vxpipe
selects that tenant and verifies the signature with its effective public key. A
tenant URL only accepts that tenant's routes. Shared application events also need
the called number to identify the tenant. Invalid credentials, unknown numbers
and ambiguous routes cannot start a call; retries cannot create a second call
after a number moves to another tenant. Active legs keep their original identity.

Signed `call.cost` events update the call's usage after it ends. Vxpipe records the
reported total, charge components and billed duration; retries do not add the same
charge again. Cost errors remain unavailable rather than appearing as zero. Keep
the original credential and its Telnyx public key available while final events
are arriving. Cost delivery must be enabled on the Voice API application.

### Twilio

Save the Account SID and Auth Token. Register a tenant telephony service using
the matching Account SID and exact saved credential ID. Trusted source-host
registration uses `mix vxpipe.telephony_service.register --tenant TENANT_KEY
--file service.json`; its metadata contains `name`, `ingress_key`,
`provider: "twilio"`, `provider_connection_id` (the Account SID) and `credential_id`.
Secrets belong in the credential record, not this metadata file.

Configure the service's incoming voice webhook in Twilio, then publish its phone
number route. Twilio uses its signed-request and media authentication path;
Telnyx's public-key field and scoped application form do not apply to it.

### Incoming and outgoing numbers

The incoming number picker searches the selected provider account and marks
numbers already assigned to another published flow. Publication checks route
conflicts again; the browser's earlier availability result is not a reservation.

For outgoing calls, publish an outgoing flow with a valid originating service and
call the [create-call API](../platform-api.md#create-and-join-a-call). A successful dial
submission is not evidence that someone answered. Reuse the same idempotency key
after a lost response; a new key can create another real call.

For a staff phone transfer, open the participant’s **Connection** tab and choose
a phone service under **Transfer connection**. If the flow answers on a fixed
number on that service, **Call from** defaults to **Incoming number**. Choose
**Another number** to change it. Otherwise, pick a caller ID directly from the
service’s inventory. You can use a number already assigned to an inbound route.
Select **Use service**, then set the destination under **Call to**.

In flow JSON, set `connection.caller_id` to `{"type":"incoming_number"}` or
`{"type":"number","number":"+15550001201"}` on the staff dial connection.
Saving, publishing and preparing a call each check the carrier inventory. If a
number becomes available after saving, retry Publish on the same revision.

Set **Ring for** on each staff phone to 5–60 whole seconds. In JSON use
`connection.ring_timeout_ms`, for example `20000` for 20 seconds. The timer
starts with the dial attempt and stops on answer. A transfer’s overall time
limit still covers preparation, ringing, briefing and acceptance. If only
eight seconds remain, a 20-second setting cannot extend that limit.

Leave **Ring for** blank to use 30 seconds for an automatic Entry dial and
the existing overall deadline for a screened transfer. The outgoing callee’s
ring time is separate.

### Acceptance checklist

Call the real number from an external phone. Verify two-way audio, one tool
request, an accepted transfer, a failed transfer and hangup from each side.
Inspect the stored outcome and authorized recording/transcript in
[Call details](../call-details.md). A signed webhook or successful synthetic
media test alone does not prove phone audibility.

Use [Call details](../call-details.md#common-failures) to investigate callbacks,
silent media and failed handoffs. Development carrier harnesses are covered in
[Testing and verification](../../development/testing.md#live-telephony).

## Models and speech

Open **Call settings → Models** to configure the defaults for this flow.

| Control | What it selects |
| --- | --- |
| AI agent type | The response path for agents that inherit the call type. |
| Text-to-Speech (TTS) | The voice that speaks an LLM agent’s reply. |
| LLM | The model that generates the text of an LLM agent’s reply. |
| Speech-to-Speech (STS) | The native speech model for an agent on the STS path. |
| Speech-to-Text (STT) | The model that transcribes the caller and any staff who inherit it. |
| Decisions | The model that evaluates enabled [guardrail](guardrails.md) questions. |

Every flow sets `defaults.model_type` to `llm` or `speech_to_speech`. On an
agent’s **Models** tab, **Inherit from call settings** follows that choice.
You can also select a type just for that agent. Within the selected path, an
agent inherits the call’s reply models unless it has its own override. An
override replaces the full selection, including its provider, model,
credential and voice. Agent speech-to-text is always a separate choice.

In a Flow definition, set `defaults.capabilities.llm` to choose the language
model for the call. Set `participants.<agent>.capabilities.llm` to choose a
different provider, model, credential or options for one agent.

Switching either type, including switching back to **Inherit**, preserves the
saved models for both paths. For example, an agent can keep a named STS voice
while using the call’s LLM and TTS. Switching the agent back to STS restores
that voice.

A draft can be saved with a missing response model or Decisions model. Review
the affected agents and fields before publishing. Both LLM and TTS are required
on the text path. STS is required on the native path. When a selected TTS model
requires a voice, choose one before saving, even if its path is inactive.
Use `credential_name` to refer to a saved provider connection.

### Agent transcripts

If a speech-to-speech model provides the words it speaks, Vxpipe uses
those words. Otherwise, open the agent’s **Models** tab and choose
**Speech to text**. Each agent, including a transfer destination, has
its own setting.

| Choice | Effect |
| --- | --- |
| **Not configured** (default) | The agent can speak without a transcript. No recognizer starts for its replies. |
| **Inherit from call settings** | Use the model and saved connection from Call settings. Changing that default changes the agent’s choice too. |
| **Provider and model** | Use this saved choice independently of Call settings. |

Each enabled agent uses separate recognition sessions and incurs separate
usage, even if the caller uses the same model. Only the part played locally
goes to recognition. A dropped connection or missing playback receipt can
leave a gap. Transcript delivery and storage still depend on media settings.

In Flow JSON, set `inherit_speech_to_text` to `true` on the agent for
inheritance. For an independent choice, omit that flag and add the following
field to the agent’s `capabilities` object.

```json
{
  "speech_to_text": {
    "provider": "mistral",
    "model": "voxtral-mini-transcribe-realtime-3-1"
  }
}
```

Omit both fields to disable agent transcription. Keep `vad` on human
selections only. Inheritance leaves the caller’s VAD setting behind.
Switching to a speech model with native transcripts preserves the saved
choice without using its credentials.

### Smallest.ai Hydra

1. Open **Integrations**, choose **Smallest.ai** and save a connection with
   an API key that has access to Hydra. The connection check tests the
   WebSocket upgrade. Access to a specific voice or model can still fail.
2. Select **Speech-to-Speech**, **Smallest.ai**, **Hydra v1.1** and a voice
   such as Zoe. Set the first message to **Wait for input**.
3. In **Call settings → Models → Speech to text**, select a caller model.
   Hydra supplies no caller or agent text. To get both transcripts, choose
   Mistral Voxtral Mini 3.1 Transcribe Realtime for the caller and explicitly
   inherit it on the agent. Use a 16 kHz room.

When you select Mistral under **Speech to text**, Voxtral 3.1 appears first
and is selected by default. Each participant uses its own connection.
For example, a Hydra agent can finish one reply, stop midway through the
next and continue on the same recognition connection. Vxpipe waits for
the last words of each played reply before sending the next one.

Saved 3.0 selections keep using 3.0, including agents that inherit a
caller's 3.0 selection. With 3.0, agent recognition closes the connection
after each reply. Choose 3.1 and publish the Flow to enable reuse.

Hydra detects speech and [decides when to interrupt](https://docs.smallest.ai/models/speech-to-speech/turn-detection-barge-in).
For example, a brief “yes” can leave the reply playing. When Hydra signals
an interruption, Vxpipe stops playback. A transcript can include only the
part played locally. Hydra’s own session can remember more of the reply.
Vxpipe ends the session on a lost connection and does not replay the turn.

### Conversation languages

In **Call settings → Models**, choose conversation languages in priority order. The flow stores the complete selection at the top level.

```json
"conversation_languages": ["en-GB", "en-US", "es-MX"]
```

Each speech model uses the hints it supports. For example, Scribe receives English as its primary language and Spanish once as a secondary language. A model that accepts a single hint skips unsupported selections and uses the first one it recognizes. Models that support regional tags can receive both English variants. Flux English uses no hints. Flux Multi keeps its multilingual model identity even with just one English hint.

Choose **Automatic** to clear the list and use each provider’s default behavior. Models without language hints and models that recognize none of the selected languages receive no hint. Existing flows without this field retain their per-model language settings, including Scribe’s legacy `options.language_code`. Setting the call-wide field explicitly overrides those settings, including when the list is empty.

### Caller turns

By default, the first nonempty transcript starts a caller turn and the
speech-to-text model decides when it ends. JSON authors can set
`speech_to_text.vad: true` beside the provider/model fields to let local voice
activity detection decide both instead. The turn starts when local speech is
detected. It ends after about 0.8 seconds of local silence. If the caller speaks
again within that window, the same turn continues.

When the turn ends, Vxpipe asks the model to finalize its text. ElevenLabs
Scribe, AssemblyAI Realtime Agent, Deepgram Flux, Gemini Transcribe Live and Fish Audio Transcribe Stream 1
support this. Cartesia Ink and Morse have no finalize command, so Vxpipe waits
a short, bounded time for their final text and otherwise ends the turn with the
latest text it received. Pauses shorter than the silence window stay in one
turn, even when the model splits them into segments.

There is no Console VAD toggle, and the setting does not apply to native
speech-to-speech models.

### Model and voice catalogs

Search the **Model** field by name or provider model ID. The recommended model appears first when available. LLM choices refresh daily from models.dev. If a saved model disappears, the editor marks it **(saved)**. Choose an available model and publish the revised flow before starting another call.

For Rime, ElevenLabs, Inworld, Mistral, Soniox, and MiniMax, the voice picker can show saved catalog data while a background job checks the provider. When the cache is empty, the picker can show live results from the provider. **Refresh voices** requests another check. Account catalogs follow the selected credential, and reconnecting loads voices for its new version. Rime shares its public catalog across connections.

The voice field shows the selected voice's catalog name. After switching the text-to-speech provider or model, select **Choose a voice** to open its catalog. When a provider supports in-app audio previews, use the play button beside a voice to hear it. **Use voice** applies the selection. Models with a voice picker require an explicit voice before the flow can be saved or published.

Deepgram supplies public model-language metadata. To enable authenticated language discovery, configure a platform connection named `catalog` for ElevenLabs or Soniox. The editor uses the adapter's language list while provider metadata is unavailable.

## Provider notes

### AssemblyAI

Connect AssemblyAI in **Integrations → AI models** with an API key and select
**United States** or **European Union**. Transcription and synthesis use that
region. Existing connections created without a region use the US. To change the
region, edit the connection and leave the masked key field empty to retain the
stored key. Select its binding separately for speech to text or text to speech.
Credential save checks the local key shape.
Account access is checked when the provider opens a session.

Choose `assemblyai-stt-3-7-realtime-agent` for caller or staff transcription.
Conversation languages steer recognition in preference order. Regional variants
that resolve to the same hint are sent once. Mandarin maps to `zh` and Cantonese
to `yue`. Empty preferences use automatic recognition.

Choose `assemblyai-tts-1` for participant or opening speech. Synthesis uses the
first supported conversation language. Without a matching preference it uses
the voice's recorded language. The voice picker includes the published defaults
for English, Spanish, German, Italian, Portuguese and French. The picker has no
field for typing a voice ID. To use a library slug, UUID or account voice copied
from the AssemblyAI dashboard, set it in the flow JSON; the editor keeps a saved
custom ID selected. Vxpipe stores the exact ID. The account must have access to
the voice when the call starts.

### Cartesia

The Cartesia connection uses one API key for recognition and synthesis. Ink 2
(`ink-2`), the default speech-to-text model, automatically detects English, French, Hindi,
Japanese and Spanish. Ink Preview (`ink-preview`) supports 44 languages and
accepts up to six hints. Set **Conversation languages** in priority order.
For Ink Preview, Vxpipe selects supported base codes, removes duplicates and
sends the first six. For example, `tl-PH`, `en-GB` and `en-US` send `tl` and
`en`. An empty selection or no supported matches uses automatic detection.
Cartesia may update its preview model. [Cartesia language reference](https://docs.cartesia.ai/use-the-api/stt/languages)

### ElevenLabs Scribe

An ElevenLabs connection supports both `scribe_v2_realtime` (Scribe v2 Realtime)
and `scribe_v3_live` (Scribe v3 Live). Select either model under Speech to text in
the editor, or set it inside a flow’s `capabilities`:

```json
{
  "speech_to_text": {
    "provider": "elevenlabs",
    "model": "scribe_v3_live"
  }
}
```

Use `credential_name` when selecting a named connection. Both models use the same
ElevenLabs API key. Existing flows keep their selected model; the default remains
Scribe v2 Realtime. Both use Vxpipe's existing transcript onset and inferred-gap
turn handling, described in [the speech runtime](../../development/speech-runtime.md#input-and-caller-turns).

### Fish Audio

Open **Integrations → AI models → Fish Audio → Connect**, name the connection and enter the Fish API key. You can use the same connection for conversation, synthesis and transcription. A tenant connection takes precedence over a platform connection with the same name. Saving the masked key checks its local format. Account access to each model requires separate verification.

Both speech-to-speech models use `realtime:write`. To browse the Fish Audio library and your workspace voices, also grant `models:read`. A voice ID contains 32 lowercase hexadecimal characters. If the connection drops, start a new conversation.

**Realtime1-Mini** (`realtime-1-mini`) handles listening, replies and speech on one connection. An optional conversation language sets the speaking locale and supplies a language hint for transcripts.

**Live 3** (`live-3`) handles caller speech and speaks replies from your agent’s language model. On the agent’s **Models** tab, choose **Speech-to-Speech**, **Fish Audio** and **Live 3**. The language model selector appears below the speech selection. Set the default `llm` under **Call settings → LLM** or override it on the agent. Connect both providers before publishing. The language model handles tools. Live 3 supplies both transcripts and needs no separate synthesis selection.

If you choose a [caller speech-to-text model](index.md#direction-and-entry-participant),
its text triggers the language model. Otherwise, Live 3 supplies the caller
text. A different agent or the Flow’s turn controls can still require
separate caller speech-to-text.

For example, use the following Flow defaults with the default Fish Audio and OpenAI connections.

```json
{
  "model_type": "speech_to_speech",
  "capabilities": {
    "speech_to_speech": {
      "provider": "fish_audio",
      "model": "live-3",
      "options": { "voice": "1c8ce946e6c847e6a3b32a88cce2a1e4" }
    },
    "llm": { "provider": "openai", "model": "gpt-6-luna" }
  }
}
```

You can save a draft with the language model unset. Publishing that draft reports which agent needs the selection. Switching the agent to Realtime1-Mini keeps the saved language model available if you switch back.

Select **S2.1-Pro** for text to speech. The voice picker searches public voices by title and language. Select **Workspace voices** to search voices visible to the connected account. Vxpipe saves the reference ID separately from the synthesis engine. If a saved voice becomes unavailable, select an accessible replacement. Opening audio and agent speech use 24 kHz mono PCM.

Conversation languages select the first supported normalization locale. Mexican Spanish and Taiwanese Mandarin use their own normalization rules. Empty preferences and unsupported locales use automatic normalization. This setting controls how numbers, dates and units are read. The voice determines the sound.

**Transcribe Stream 1 (preview)** requires preview access. It accepts 16 kHz mono PCM, detects language automatically and revises partial transcripts until the server commits the turn. The model uses silence-based turn detection. No language hint is sent.

[Fish Audio key scopes](https://docs.fish.audio/developer-guide/getting-started/api-keys-and-scopes) · [Duplex Converse](https://docs.fish.audio/features/duplex-api) · [Realtime](https://docs.fish.audio/api-reference/endpoint/websocket/realtime) · [Streaming synthesis](https://docs.fish.audio/api-reference/endpoint/websocket/tts-live) · [Preview transcription](https://docs.fish.audio/api-reference/endpoint/websocket/asr-realtime)

### Google Gemini text-to-speech

Select **Google AI Studio** for text-to-speech, then choose a voice such as
**Kore** or **Puck**. New selections use **Gemini 3.8 Flash TTS**.
[Google recommends Flash-Lite for low latency](https://aistudio.google.com/docs/models/gemini-3.8-flash-tts#when-to-use-which-tts-model).
Both stream audio as they generate it. Vxpipe sends the first supported conversation language
as a hint. If none matches, Google detects the language from the text.
Check [language coverage](https://aistudio.google.com/docs/speech-generation#languages)
before switching. For example, use Flash for Thai.

Saved selections keep **Gemini 3.1 Flash TTS Preview** and their voice.
[Google plans to retire the preview](https://ai.google.dev/gemini-api/docs/models/gemini-3.1-flash-tts-preview)
on **30 January 2027 at 9 AM Pacific**. To migrate, update the call default
and any participant overrides in a draft. Choose a voice after changing the
model. Review opening messages and briefings for spoken directions. For example,
replace “Say welcome cheerfully” with “Welcome!” because
[3.8 reads the text literally](https://aistudio.google.com/docs/models/gemini-3.8-flash-tts#migration-guide).
Test and publish the draft. You can republish the earlier revision while
Google still serves the preview. ZenMux has a separate model selection.

### Google Gemini Live

For turn-based speech, connect Google AI Studio. New speech-to-speech selections
recommend `gemini-live-1`. You can also choose `gemini-4-live`. The picker searches
[Google’s prebuilt voices](https://aistudio.google.com/api-reference/voices/list-voices).
Choose a preset such as `Kore` or `Puck`. The first supported conversation
language sets the preferred voice locale. If none matches, Google defaults to
`en-US` voice conditioning. Both models support provider or external turn detection.
Keep provider detection for transfer destinations.

For continuous audio, choose [Gemini Live Duplex 1](https://aistudio.google.com/docs/live-api/duplex)
(`gemini-live-duplex-1`). Google controls when to speak and when to yield.
Choose a preset such as `Fola` and keep turn detection set to `provider`.
For a configured greeting, Vxpipe asks the model to speak first even if the caller
is silent. For a fixed greeting, Vxpipe verifies the words before playback
and ends the session if verification fails or takes longer than 30 seconds.
The model accepts audio and tool results during the call. For typed turns
or the private notices required by
`data_request`, choose a turn-based model. A draft can keep that combination
while you edit, and publication identifies the affected agent.

Existing `gemini-3.8-live` selections keep their voice list and settings.
To upgrade, select a new model, test it and publish the Flow.

### Inworld

Connect Inworld in Console with an API key from Inworld Portal. Testing the credential checks access to the workspace voice catalog. Voice discovery and previews use the workspace associated with the selected service binding.

Select `inworld/inworld-stt-1` for recognition and `inworld-tts-2` for synthesis. Recognition sends the first supported base language as a hint. Cantonese uses `yue` and Mandarin uses `zh`. For English, Chinese, Cantonese, Japanese, Korean, Russian, and Hindi, the hint also constrains the output script. Synthesis preserves supported Tier 1 locales such as `es-MX` and `es-ES`. Both models use automatic detection when no preference matches.

Use **Choose a voice** to browse or preview workspace voices. Native language describes the voice. Select the synthesis language separately. The call saves the exact voice ID, such as `Ashley`, and keeps it if catalog access later changes.

### MiniMax

In **Integrations → AI models → MiniMax**, select **International** or **Mainland China**
and enter the API key for that region. **Test credentials** checks access to the
selected region's account voice library. Existing connections without a saved region use
International. Synthesis also requires access to Speech 2.8 Turbo and
sufficient balance. Save the binding in the intended tenant or platform scope.
Select the MiniMax connection under **Text to speech** for an opening message or agent.

Select `speech-2.8-turbo` and choose a system, cloned, or generated voice. The
default is `English_expressive_narrator`. The picker searches account voice IDs
and display names. A saved ID can still appear after its voice has been deleted.
Choose a replacement if synthesis fails for that ID.

The first supported Conversation Languages preference sets the language boost.
For example, Canadian French selects French, Mandarin selects Chinese, and
Cantonese selects Chinese,Yue. Empty or unmatched preferences use automatic
detection. Changing the language leaves the selected model and voice in place.
Each utterance requests raw mono PCM at 24 kHz on a fresh streaming connection.

### MorseCode API

Both **MorseCode Local** and **MorseCode API** are diagnostic providers. An
operator must [enable MorseCode](../operations.md#morsecode-api-provider)
before either appears in a new flow. Local runs without credentials.

Connect **MorseCode API** under **Integrations → AI models** with a **Base URL**.
For the hosted service enter `https://morsecode.vxpipe.com/`. A self-hosted
server must first be trusted by the operator through `MORSE_CODE_API_BASE_URL`;
enter that same origin as the connection's Base URL. The connection test checks
reachability at the chosen origin with no API key. Existing compatibility-key
connections keep working without changes.

Select `morse_stt_v1` for recognition and `morse_v1` with the Morse voice for
synthesis. The service exchanges Morse tones, not human speech.

### OpenAI GPT-Live

Connect an OpenAI API key with access to Live sessions and Responses. For
speech-to-speech agents, choose `gpt-live-1.2` or `gpt-live-1.1`. Both default
to the `marin` voice and delegate reasoning and tools to `gpt-6-luna`.
Set `options.voice` and `options.backend_model` on the speech selection
to change them independently. Both use the same OpenAI connection.

Saved `gpt-live-1` selections retain their original settings, including the
`gpt-5` default. [OpenAI schedules retirement for June 1, 2027](https://developers.openai.com/api/docs/deprecations).
Select the new speech model, check access to the delegated model, test a call
and publish the updated Flow. If OpenAI refuses the model or acknowledges
a different model, startup stops. Check the IDs and account permissions.

### Sarvam

Connect **Sarvam** under **Integrations → AI models**. Enter the API key
from the Sarvam dashboard. Testing the connection
checks read access to the provider’s model catalog. Speech access depends on the account's endpoint
permissions. Select the saved connection for the capability.

Select **Saaras v4** for transcription and **Bulbul v4 Flash** for synthesis.
For agent reasoning, choose a separate model inference provider. In an older flow with Sarvam inference, change that selection and publish a new revision. Conversation languages are tried in order.
For example, Hindi (`hi`) selects `hi-IN`; an unsupported regional variant
such as `en-US` is skipped. Recognition falls back to automatic detection and
synthesis to English (India). The voice picker searches personas by name, ID
and use case. Preview plays a short synthesis using the selected connection.
The speaker ID stays the same when the conversation language changes.

### Soniox

Connect Soniox in Console with the project API key and region (United States, European Union, Japan or India). **Test credentials** lists STT models in the selected region. To change the region on an existing connection, select the new region and leave the masked key field empty to retain the stored key.

Choose `stt-rt-v6` for caller transcription. It uses ordered, distinct supported conversation languages as non-strict recognition hints and detects languages automatically when there are no hints. Soniox's endpoint marker closes a provider-owned turn. With local VAD enabled, Vxpipe owns the boundary and waits briefly for final text.

Choose `tts-rt-v2` for speech synthesis. Synthesis uses the first supported conversation language and defaults to English. Simplified Chinese, Latin-script Serbian and Bosnian, and Cyrillic Kazakh are supported for synthesis. The initial voice is Adrian. Browse shared voices from the selected connection and model by gender, age, accent, use case or style. Select **Use voice** to store its exact ID. Listen to samples under **Text-to-speech → Voices** in the [Soniox Console](https://console.soniox.com/).
