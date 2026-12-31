---
title: Flows
description: Author and publish incoming or outgoing conversations without exposing credentials.
sidebar:
  order: 1
  label: Overview
---

A flow defines one kind of call: who calls whom, which agents and staff take part,
the models they use, the tools and transfers they may request, and what is
recorded. Open a tenant's **Flows** and click **New flow** to open an unsaved
incoming-call draft in the editor. The caller starts on the web connection. If you have a phone service but no available language model, the draft starts with a staff phone. Choose the connection and enter a destination before publishing. You
can also open an existing flow from the list. Call direction is fixed after the
first save.

You can also use the `vxpipe-flow-editor` skill through [Platform MCP](../platform-mcp.md#use-a-coding-agent). Specify privacy, greetings, handoffs and timing in plain language. Review the saved draft and any validation errors before publishing.

In the editor, give each agent a prompt of at least 100 characters, select its
capabilities and define the transfers it may request. New agents start with the
Hangup tool enabled; you can edit or remove it in Tools.

The rest of this section covers each part of a flow:

| Page | What it configures |
| --- | --- |
| [Asterisk SIP accounts](asterisk.md) | Private PBX logins, incoming calls and transfers to extensions. |
| [Configuring telephony and models](telephony-and-models.md) | Phone numbers and carriers, and the LLM, speech and voice models agents use. |
| [Variables](variables.md) | Structured call state and which agents can read or write it. |
| [Calling tools](calling-tools.md) | Platform, variable and MCP tools available to agents. |
| [In-call data requests](in-call-data-requests.md) | Asking an external service for a decision, waiting and restricting transfers. |
| [Transfer to agents](transfers.md) | Handing the caller to another agent or a staff member. |
| [Keypad menus](keypad-menus.md) | Phone keypad presses that transfer or set variables. |
| [Recording](recording.md) | Whether call audio is recorded, and for whom. |
| [Guardrails](guardrails.md) | Questions checked before and after agent turns and transfers. |
| [Opening audio](opening-audio.md) | What the caller hears on pick-up and while waiting. |

## Identity and publication

Flow IDs are database integers encoded as decimal strings, such as `"123"`.
They are allocated by the server and are not editable slugs or UUIDs. Flow names are
display labels and need not be unique. Every lookup remains tenant-scoped.

Saving updates the working draft without changing the published version number.
**Publish** checks the saved revision against the current model requirements.
For example, an older draft might need a caller speech-to-text model after
you add a transfer to an agent that requires one. If a model is missing, choose it and
save the draft again. The current live version keeps serving calls.

Publishing a change creates the next version and updates its incoming routes.
Repeating the same publication keeps the version, date and routes. Calls that
are already prepared or running keep their original version. Saving or
publishing never dials a phone number.

The editor and list show **v6 Published** or **v6 · Unpublished changes**, and
**Draft** before the first publication. Unsaved browser edits are marked separately.
Click the editor badge to see the latest three published versions and dates, with
**Live** marking the current one. Saved unpublished changes appear above them with
the last-save date. This is a reference list, not a version-switching control.
Existing installations may initially show only their known current publication.

In the editor, **Publish** saves valid unsaved edits first, then publishes that
saved revision. Use **Save as draft**
in the actions menu to save without publishing. A draft can retain a written opening while its default voice is being configured.
If publication fails after the save, the editor reports that it saved a draft
revision and keeps your unsaved edits in the editor. Errors point to the relevant
participant or setting.

The editor's ellipsis menu opens the JSON source. Current new source uses
`schema_version: "20261128.01"`. Use the
[development example](../../../../examples/flows/development.json) as a complete
text-call starting point; supply the selected provider credential before saving.
The [Platform API](../platform-api.md#tenants-flows-and-provider-catalogs) and
[Platform MCP](../platform-mcp.md) save and publish the same source.

Give each agent its own key under `participants`. If you paste two
`billing` entries, **Apply JSON** points to the second one, even if the
entries are identical. The text stays available to edit. Correct the key or
remove the extra entry before saving or publishing. **Discard JSON changes**
returns to the current draft.

## Review a flow

Open **Review** beside **Dialer**. The error and warning counts open their
respective tabs directly. You can return to **Editor** with your changes intact,
even during a test call.

- **All** lists errors first, followed by warnings.
- **Errors** includes findings from the editor and the last save or publish.
  **Show** takes you to the relevant setting. **Show source** opens the flow
  JSON when there is no corresponding field. You can save a draft with missing
  models. If a number was missing from inventory, save or publish again after
  adding it to the service.
- **Warnings** can point out that recording is unavailable on this installation.
  If you use speech-to-speech, one warning names the agents that still depend
  on the selected caller speech-to-text model and explains why. For example,
  Reception can transcribe the caller while Billing needs speech recognition
  for its language model. Your selection stays in place even when no agent
  needs it. Warnings are for information only. They won’t prevent you from
  saving or publishing this flow.
- **Cost Preview** lists models by capability and shows who uses each one.
  A shared model appears once per capability. **Entire call** marks the
  caller’s speech-to-text model. If staff use it too, their names appear
  alongside that label. **Unknown** marks a missing price or model name.
  If a saved model is no longer listed, its provider and
  ID stay visible. If no prices are available yet, the list still shows all
  the models. A price of $0.00 means the published rate is zero.
  Missing prices do not affect saving, testing or publishing. A missing
  required model still appears in Errors.

### How Cost Preview estimates a minute

Console checks [models.dev](https://models.dev/experimental/v2.0/api.json?type=chat,decision)
for language and Decisions rates and the [Vxpipe directory](https://directory.vxpipe.com/v1/pricing.json)
for speech rates. Console caches each source for at least 24 hours. The editor
loads the latest cached prices when you open a flow. Edits recalculate the preview
locally. Prices stay out of saved drafts, and neither source receives your flow.

The low and high estimates assume the least or most expensive agent handles
the conversation for a minute. Each estimate uses that agent’s full set of
models, including a separate language model if the speech model needs one.
Shared caller recognition counts once. If the agent needs a separate
transcript of its own speech, that stream counts too, even when both use
the same model. Each agent needs its own selection for this purpose.
If a required model, rate or usage assumption is missing, **Estimate
unavailable** explains why. You can still see the other prices, grouped
by capability, including **Speech-to-speech (STS)**.

For language and Decisions models, check the **Price (USD)** column for
changes by time or date. Each row pairs the input and output prices for
one million tokens. All times and date changes use UTC.

- **Off-peak rate** and **Peak rate** show the two prices. A weekday peak
  might run from 01:00 to 04:00 and 06:00 to 10:00, except on public holidays
  in China. The estimate includes minutes at both rates.
- **Before** and **From** show an upcoming change. The estimate uses today’s
  rate. For a January 1 change, only the new price appears from 00:00 UTC
  on January 1. An open preview updates automatically. If your device slept
  through the change, allow up to a minute after waking for the preview
  to catch up. This uses the prices already loaded in the editor.
- **Price varies** means the schedule could not be determined. You can still
  see the base rate when available. The estimate is unavailable if a required
  schedule is unclear or two schedules for one agent cannot be combined.

The estimate uses standard service prices. A weekday discount that excludes
batch jobs still applies to calls. Rates restricted to batch jobs, a special
service tier, a region or a particular context length are excluded.

Where applicable, the estimate uses one minute per speech stream, 500 spoken
characters for text-to-speech, 4,000 input and 250 output tokens for the
language model, and two Decisions checks of 120 input and 12 output tokens
each. These are examples. Actual usage varies. The estimate excludes the
Entry greeting, staff speech and briefings, phone charges, tools and storage.

## Test an incoming draft

Open an incoming flow and select **Dialer**. You need permission to edit the
flow in this tenant. You can try it before publishing, even if you have no
access to Calls or diagnostics. You can have one test call at a time in each
tenant, including across tabs and flows.

**Check the destinations first.** Your browser takes the caller's place.
The rest of the flow runs with the configured services. A staff phone or SIP
extension can ring as soon as the call connects. Models and telephony can
incur charges, and [data requests](in-call-data-requests.md) and
[tools](calling-tools.md) can change records in other systems. Use test
destinations if you want to avoid contacting real people or updating live data.
Outgoing flows and staff who answer in a browser are unsupported in the dialer.

1. Check the caller in the header. **WebRTC** has no caller phone number.
   For an incoming phone or SIP connection, the simulated caller is
   `+1234567890`. The receiving line or extension stays as configured.
2. Select **Start call**. For a new flow or unsaved edits, choose
   **Save draft & Proceed** to save and test the draft without publishing.
   **Cancel** or **Escape** closes the prompt without starting a save or a call.
   If a save you started earlier finishes while you decide, the prompt stays
   open. Proceeding uses that revision without saving it again. An unchanged
   draft skips the prompt. If a save fails, your edits and the previous call
   result stay available.
3. The Dialer checks the saved revision. Allow microphone access when your
   browser asks. You can cancel while waiting. The Dialer waits for permission
   before it fetches a wait sound or connects the call.
4. Speak or use the [keypad](keypad-menus.md#keypad-presses-during-a-call).
   Watch **Conversation** and **Variables** to check what the flow did.
   For example, if an agent's keypad maps **1** to
   `service_request.callback_requested`, press **1** and check that the
   variable changes to `true`.
5. Switch to **Editor** to inspect or edit the graph during the call. The
   current call keeps its original revision. Mute the microphone and turn
   off the speaker independently. If your browser blocks playback, choose
   **Enable sound**. The opening and menu timer keep running while sound
   is blocked, so the flow can transfer or hang up before you hear it.
6. Select **End call** to review the result. Switch away and back to see
   **Previous call**, or select **Call again**. If you edited the flow
   during the call, the Dialer asks before saving those changes too.
   A new connection replaces the previous result. If your connection fails,
   wait for the old call to finish closing before starting another.

Only the originating editor tab can control or review the call. Leaving the
editor, reloading or losing edit access ends your access to the result.
Test calls stay out of **Calls** and have no audio recording. A gap in live
updates can leave an incomplete result.

The usual flow and tenant duration settings apply. Vxpipe ends any remaining
call and deletes its private data one hour after the test was created,
including time spent connecting. For example, a test created at 12:00 and
ended at 12:05 expires at 13:00. That deadline also applies if you're still
talking. If a staff phone is ringing or connected, Vxpipe requests a hangup
and clears the test call without waiting for the carrier to reply. Deletion
leaves your saved draft intact. Charges and copies held by external services
can remain.

## Direction and entry participant

Select the Entry card to open **Call settings → Connection**. Set the handler,
connection and opening here. For outgoing calls, this tab also sets the ring
timeout. The caller or callee remains a human participant in the source.
Choose the caller’s model in **Call settings → Models → Speech to text**.
A Flow needs this model if any agent uses LLM and text-to-speech, controls
turns in external or hybrid mode, or requires separate caller text. Otherwise,
the speech model can supply the caller transcript. Staff can inherit the
caller’s model or choose their own in **Models**. For agents without native text, [agent transcription](telephony-and-models.md#agent-transcripts)
defaults to **Not configured**. In the participant’s **Models** tab, choose
**Inherit from call settings** or select a compatible provider and model to enable it.

Your choice applies across speech agents, including Fish Live 3. A caller
utterance triggers one reply even if the speech model also hears it.
You can try the saved draft in the Dialer while the live version continues
to use its original model. Publish when you want new calls to switch.
If the behavior changes, publishing creates a new version even when you
haven’t edited the Flow. Publishing again leaves the version unchanged.

Only the initial handler can use external or hybrid turn control as a transfer
destination. For an alternate speech-to-speech destination, choose provider
turn control. Draft issues identify each transfer or keypad action to correct.

**Save transcripts** controls storage. Live transcript routes determine which
participants can receive recognized speech, including when saving is off.

Exactly one of these direction blocks is present:

```json
{"incoming_call":{"caller":"customer","handled_by":"receptionist"}}
```

```json
{"outgoing_call":{"callee":"customer","handled_by":"receptionist","ring_timeout_ms":30000}}
```

An incoming caller is human with a receive/start-call connection. Its handler may
be an agent or human. Web connections admit a browser; phone connections name a
saved telephony service and an E.164 number.

An outgoing callee is human with a phone dial connection; its handler is an agent.
The destination is a fixed E.164 `number`, or the call-creation request's `to` when
the flow omits a number. The initial destination cannot come from a call variable.
The initial outgoing leg uses the saved service’s outbound caller ID. Ring timeout defaults to 30
seconds and accepts 5–60 seconds. See [Configuring telephony and models](telephony-and-models.md).

### Ring a staff phone first

To send callers straight to the library desk, set up a human participant with a
[fixed phone number](telephony-and-models.md) or [private extension](asterisk.md).
Set **Ring for** to 20 seconds on the librarian’s **Connection** tab. In Entry,
choose **Librarian** under **Handled by**. Under **If unanswered**, choose
**End call**, an agent or another staff member with a fixed number or private
extension. Variable destinations are available only for ordinary transfers.

This example rings the librarian first, then the backup desk if the librarian
is busy or does not answer. Each phone uses its own ring time. If the second
attempt fails, the call ends. If Vxpipe cannot confirm the first attempt has
stopped, it ends the call without starting another dial.

```json
{"incoming_call":{"caller":"customer","handled_by":"librarian","phone_handler":{"fallback":"backup_desk"}}}
```

For **End call**, use `"phone_handler": {}`. The explicit setting is required
for a dialed handler. Omit it for an agent or direct receiver.

By default the caller hears ringing while the phone dials. Use
[Transfer to human](opening-audio.md#wait-sounds) for silence or custom audio.
Once the phone answers and
audio is ready, both people can speak. **Voicemail can answer too.** If the
person must confirm before joining, use a [screened transfer](transfers.md).

## Who speaks first

Use the agent participant's `first_message.mode` to choose who speaks first.

| Console option | API value | Behavior |
| --- | --- | --- |
| Wait for input | `wait_for_input` | The agent waits for the caller to speak. |
| Agent speaks first | `agent_speaks_first` | The model creates a brief greeting based on the agent prompt. |
| Fixed text | `fixed_text` | The agent says the exact greeting in `first_message.text`. |

The initial incoming agent defaults to **Wait for input**. The initial outgoing
agent defaults to **Agent speaks first**. Saved flows using the earlier
`generated` and `fixed` values still work. To play something before any agent
starts, use the Entry [opening](opening-audio.md).

## Participant names and prompt mentions

In flow JSON, participant keys that start and end with `__` are reserved for internal use. You can use `room` as a participant key.

Use **Agent name** for AI and human agents. In **Call settings → Connection**, use **Caller name** for incoming calls and **Callee name** for outgoing calls. Each name must be unique within the flow. Select that name on the canvas, in **Handled by**, or in the transfer tool’s allowed destinations. New participants receive a short reference such as `p5`. Renaming a participant updates its label throughout the editor and preserves its connections. Existing participants use their original reference as their name until you give them one.

Agent prompts accept Markdown. Type `@` in prose to open the mention list. It includes the agent’s allowed transfer destinations and its enabled tools. Keep typing in the prompt to filter, then select a result to bind it. Escape leaves what you typed as ordinary text. Email addresses and unselected or pasted tool and participant names stay literal.

Agents appear with a bot or person icon and their current name. Tools appear with a wrench. For an MCP tool, the displayed name joins the connection name shown in the agent’s **Tools** settings and the actual tool name with a dot. For example, `@tododist-mcp-server`, `@create_tasks` and `@tododist-mcp-server.create_tasks` can all find **tododist-mcp-server.create_tasks**. Selecting it shows that dotted name in the prompt, including after reopening. The model receives the registered tool name.

Type `{{` to find fields in sections this agent can read. A complete reference such as `{{case.status}}` binds automatically when typed or pasted in prose. Inline and fenced code can contain literal examples. When a target becomes unavailable, replace the highlighted occurrence or convert it to plain text.

For example, select **Transfer** and **Billing desk** while composing “Use Transfer to reach Billing desk.” The agent stores the following prompt and bindings when the destination’s key is `p5`:

```json
{
  "prompt": "Use @tool:transfer to reach @participant:p5.",
  "transfers": ["p5"],
  "prompt_mentions": [
    {"start": 4, "end": 18, "text": "@tool:transfer", "kind": "tool", "tool_ref": "transfer", "target": {"type": "participant_transfer"}},
    {"start": 28, "end": 43, "text": "@participant:p5", "kind": "participant", "syntax": "qualified", "participant_ref": "p5"}
  ]
}
```

The model receives “Use transfer to reach p5.” Copying a selected participant or tool copies its authored Markdown token. Pasting that token leaves it literal until you select a binding. Previously saved participant mentions such as `@Billing desk` keep their original spelling and binding.

Source ranges count UTF-8 bytes from the start of the prompt. The end offset is exclusive. When sending source through HTTP or MCP, include a binding for each occurrence that should compile. For example, a prompt beginning with `{{case.status}}` uses `{"kind":"variable","section":"case","field":"status","text":"{{case.status}}","start":0,"end":15}`. The model sees `case.status` and can use `read_variables` to read its value. Use bracket notation for fields such as `{{case["claim number"]}}`.

The editor accepts flow source using `20261128.01`. Opening a saved revision preserves its authored names, references and source. If a tab opened before the editor update encounters a save conflict, copy any unsaved instructions, refresh the browser page, reopen the latest revision and reapply your edit. Select any participant or tool you want to bind.
