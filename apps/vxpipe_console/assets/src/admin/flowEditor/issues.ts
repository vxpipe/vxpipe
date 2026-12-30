import { stringifySourceJson } from "./source-json";
import { isDraftIssueCode, recheckedOnPublish } from "./draft-issues";
import { actionOutcome, locateIssue, type ActionResult } from "./errorPresentation";
import type { FlowSource, SourceIssue } from "./types";

export function mergeIssues(client: SourceIssue[], backend?: SourceIssue): SourceIssue[] {
  if (!backend) return client;
  if (!client.some((issue) => sameIssue(issue, backend))) return [...client, backend];
  let replaced = false;
  const next: SourceIssue[] = [];
  for (const issue of client) {
    if (sameIssue(issue, backend)) {
      if (!replaced) {
        next.push(backend);
        replaced = true;
      }
    } else {
      next.push(issue);
    }
  }
  return next;
}
export function issueCounts(source: FlowSource, issues: SourceIssue[]) {
  const nodes = new Map<string, number>();
  const tabs = new Map<string, Map<string, number>>();
  for (const issue of issues) {
    const location = locateIssue(source, issue.path);
    if (!location) continue;
    nodes.set(location.nodeId, (nodes.get(location.nodeId) ?? 0) + 1);
    const entryConnection = location.nodeId === "$settings" && location.tab === "connection";
    if (entryConnection || location.nodeId === "$source") nodes.set("$entry", (nodes.get("$entry") ?? 0) + 1);
    const counts = tabs.get(location.nodeId) ?? new Map<string, number>();
    counts.set(location.tab, (counts.get(location.tab) ?? 0) + 1);
    tabs.set(location.nodeId, counts);
  }
  return { nodes: Object.fromEntries(nodes), tabs: Object.fromEntries([...tabs].map(([node, counts]) => [node, Object.fromEntries(counts)])) };
}
const fieldCodes = new Set(["invalid_flow", "unsupported_call_plan", "flow_not_publishable", "missing_model_selection", "provider_credential_unavailable", "provider_service_forbidden", "telephony_caller_id_missing", "invalid_telephony_route", "private_flow_material", "caller_id_required", "caller_id_invalid", "caller_id_incoming_unavailable", "caller_id_not_in_inventory", "phone_entry_loop", "opening_model_conflict"]);
// The server and inspector have a few known wording differences. Do not
// collapse other reasons just because two consumers share a field.
const equivalentCallerReasons: Record<string, string[]> = {
  caller_id_required: ["Choose a caller ID (Call from) for this transfer.", "Choose a caller ID for this connection."],
  caller_id_invalid: ["Caller ID must be a valid E.164 number, for example +15550001000.", "Enter a full E.164 caller ID number."],
  caller_id_incoming_unavailable: ["Same as incoming number needs a fixed phone incoming connection on the same service.",
    "Choose a number on this service. The incoming number is unavailable here."],
};
function samePath(a: string[], b: string[]): boolean {
  return JSON.stringify(a) === JSON.stringify(b);
}
function sameIssue(a: SourceIssue, b: SourceIssue): boolean {
  if (a.code !== b.code || !samePath(a.path, b.path)) return false;
  if (a.reason === b.reason) return true;
  const pair = Object.hasOwn(equivalentCallerReasons, a.code) && equivalentCallerReasons[a.code];
  return !!pair && pair.includes(a.reason) && pair.includes(b.reason);
}

// A persisted model error can name several consumers in one reason. Match
// complete sentences, preserving the richer server description in the list.
function consumerReasons(issue: SourceIssue): string[] {
  return issue.reason.replace(/ Required by .+\.$/, "")
    .replaceAll("needs a briefing voice. Choose Text-to-Speech on this participant", "needs a briefing voice. Choose Text-to-Speech on this agent")
    .split(/(?<=\.) (?=\S+ (?:requires |needs a briefing voice\.))/);
}
function covers(server: SourceIssue, local: SourceIssue) {
  return sameIssue(server, local) || (server.code === "missing_model_selection" && local.code === server.code &&
    samePath(server.path, local.path) && consumerReasons(local).every(reason => consumerReasons(server).includes(reason)));
}
export function backendIssue(source: FlowSource, result: ActionResult): SourceIssue | undefined {
  const error = result.error;
  if (result.status === 401 || !error || !fieldCodes.has(error.code)) return undefined;
  return { code: error.code, path: error.path ?? [], reason: error.code === "private_flow_material" ? actionOutcome(source, "save", result).message : error.reason || actionOutcome(source, "save", result).message };
}
export function backendIssues(source: FlowSource, result: ActionResult): SourceIssue[] {
  if (result.status === 401) return [];
  const listed = result.error?.validationErrors ?? result.validationErrors;
  if (listed?.length) {
    const rows: SourceIssue[] = [];
    for (const issue of listed) {
      if (!issue || typeof issue.code !== "string") continue;
      if (!fieldCodes.has(issue.code)) {
        rows.push({ code: issue.code, unrecognized: true, path: [],
          reason: "The server reported another validation error. Check the flow source and save again." });
        continue;
      }
      const path = Array.isArray(issue.path) && issue.path.every(part => typeof part === "string") ? issue.path : [];
      const safe = backendIssue(source, { error: { code: issue.code, path, reason: issue.reason } });
      if (safe) rows.push(safe);
    }
    if (rows.length) return rows;
  }
  const single = backendIssue(source, result);
  return single ? [single] : [];
}
export function mergeBackendIssues(client: SourceIssue[], backends: SourceIssue[]): SourceIssue[] {
  const backendList: SourceIssue[] = [];
  for (const backend of backends) {
    if (!backendList.some((issue) => sameIssue(issue, backend))) backendList.push(backend);
  }
  const merged = client.filter((issue) =>
    !isDraftIssueCode(issue.code) || !backendList.some((backend) => covers(backend, issue)));
  for (const backend of backendList) {
    if (!merged.some((issue) => sameIssue(issue, backend))) merged.push(backend);
  }
  return merged;
}
function connectionInputs(flow: FlowSource, issue: SourceIssue) {
  const key = issue.path[1];
  const person = flow.participants[key];
  if (person?.type !== "human") return;
  const c = person.connection;
  const entry = flow.incoming_call;
  const common = [c.service, c.mode, c.admission];
  if (issue.code === "phone_entry_loop") {
    const automatic = !!entry?.phone_handler && (entry.handled_by === key || entry.phone_handler.fallback === key);
    return [...common, c.sip_credential_id, c.number, automatic];
  }
  const caller = entry && flow.participants[entry.caller];
  const incoming = caller?.type === "human" && c.caller_id?.type === "incoming_number"
    ? [caller.connection.service, caller.connection.number, caller.connection.mode] : undefined;
  return [...common, c.caller_id, incoming];
}

function speechInputs(flow: FlowSource, key: string) {
  const agent = flow.participants[key];
  if (agent?.type !== "agent") return;
  const defaults = flow.defaults?.capabilities;
  const mode = agent.model_type ?? flow.defaults?.model_type ?? "llm";
  const selected = mode === "speech_to_speech" ? agent.capabilities?.speech_to_speech ?? defaults?.speech_to_speech : undefined;
  return { mode, provider: selected?.provider, model: selected?.model, control: selected?.options?.turn_control };
}

// The public API projects consumer details to text. A partial catalogue
// cannot disprove a server requirement. Reconcile each named consumer even
// when the server grouped several agents at one editable field.
function retainModel(issue: SourceIssue, before: FlowSource, after: FlowSource, local: SourceIssue[]) {
  const kind = issue.path.at(-1);
  const missing = pathValue(after, issue.path) === undefined;
  const matching = local.filter(client => covers(issue, client));
  const unchanged = (key: string) => {
    const current = speechInputs(after, key);
    return current && stringifySourceJson(current) === stringifySourceJson(speechInputs(before, key));
  };
  if (kind === "speech_to_text" && missing) {
    const [reason, required] = issue.reason.split(" Required by ");
    if (required) {
      const remaining = required.replace(/\.$/, "").split(", ").filter(label => unchanged(label.split(" (")[0]));
      return remaining.length ? { ...issue, reason: reason + " Required by " + remaining.join(", ") + "." } : undefined;
    }
    if (!matching.length && Object.keys(before.participants).some(key => unchanged(key))) return issue;
  }
  const reasons = consumerReasons(issue);
  const remaining = reasons.filter(reason => {
    if (matching.some(client => consumerReasons(client).includes(reason))) return true;
    if (kind !== "llm" || !missing) return false;
    const owner = reason.match(/^(\S+) requires llm for agent replies\./)?.[1];
    if (!owner) return false;
    return unchanged(owner) && !after.participants[owner]?.capabilities?.llm;
  });
  if (remaining.length === reasons.length) return issue;
  return remaining.length && missing ? { ...issue, reason: remaining.join(" ") } : undefined;
}

function unsupportedInputs(flow: FlowSource, issue: SourceIssue) {
  const target = pathValue(flow, issue.path);
  if (typeof target === "string" && issue.reason.includes("Only the initial handler can receive caller activity.")) {
    const initial = flow.incoming_call?.handled_by ?? flow.outgoing_call?.handled_by;
    return [target, initial === target, speechInputs(flow, target)?.control];
  }
  const owner = issue.reason.match(/^The data_request tool on (\S+) needs private notices during a call\./)?.[1];
  if (owner) {
    const agent = flow.participants[owner];
    const speech = speechInputs(flow, owner);
    return [speech?.mode, speech?.provider, speech?.model, agent?.type === "agent" && !!agent.tools?.data_request];
  }
  return target;
}

export function retainBackendIssue(issue: SourceIssue | undefined, previous: FlowSource, next: FlowSource, nextClientIssues?: SourceIssue[]): SourceIssue | undefined {
  if (!issue) return undefined;
  if (issue.unrecognized || !issue.path.length) return issue;
  if (issue.code === "unsupported_call_plan") {
    return stringifySourceJson(unsupportedInputs(previous, issue)) === stringifySourceJson(unsupportedInputs(next, issue)) ? issue : undefined;
  }
  if (recheckedOnPublish(issue.code)) {
    return stringifySourceJson(connectionInputs(previous, issue)) === stringifySourceJson(connectionInputs(next, issue)) ? issue : undefined;
  }
  if (isDraftIssueCode(issue.code) && nextClientIssues !== undefined) {
    if (nextClientIssues.some(client => sameIssue(client, issue))) return issue;
    if (issue.code !== "missing_model_selection") return undefined;
    return retainModel(issue, previous, next, nextClientIssues);
  }
  return stringifySourceJson(pathValue(previous, issue.path)) === stringifySourceJson(pathValue(next, issue.path)) ? issue : undefined;
}
function pathValue(source: FlowSource, path: string[]): unknown {
  let value: unknown = source;
  for (const part of path) {
    if (value === null || typeof value !== "object" || !Object.hasOwn(value, part)) return undefined;
    value = (value as Record<string, unknown>)[part];
  }
  return value;
}
