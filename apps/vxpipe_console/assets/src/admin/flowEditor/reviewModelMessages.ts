import type { ModelCatalog } from "../modelCatalog";
import { callerSelection, callerTranscription } from "./callerTranscription";
import type { ReviewFinding } from "./FlowReview";
import { effectiveParticipantName } from "./participant-names";
import type { FlowSource, SourceIssue } from "./types";

const list = new Intl.ListFormat("en-US");
const callerPath = ["defaults", "capabilities", "speech_to_text"];
const callerReason = "This flow requires caller speech recognition. Choose a model in Call settings → Models → Speech-to-Text.";

function entryName(source: FlowSource) {
  const { key } = callerSelection(source);
  const name = key && source.participants[key]?.name;
  return name || (source.outgoing_call ? "Callee" : "Caller");
}

function explainDependency(agents: ReturnType<typeof callerTranscription>["agents"]) {
  const byReason = new Map<string, string[]>();
  for (const agent of agents) {
    if (!agent.needs) continue;
    const names = byReason.get(agent.reason) ?? [];
    names.push(agent.name);
    byReason.set(agent.reason, names);
  }
  return Array.from(byReason, ([reason, names]) =>
    list.format(names) + (names.length === 1 ? " needs" : " need") + " it " + reason + "."
  ).join(" ");
}

const modelNames = new Map([
  ["llm", "Language model"], ["text_to_speech", "Text-to-speech model"],
  ["speech_to_speech", "Speech-to-speech model"], ["decisions", "Decision model"],
]);

// The API projects the consumers to a final "Required by" sentence. Never
// reconstruct a saved requirement from a potentially incomplete local catalog.
function namedConsumers(source: FlowSource, reason: string, recognition: boolean) {
  const [message, suffix, extra] = reason.split(" Required by ");
  if (extra !== undefined || !suffix?.endsWith(".") || (recognition && message !== callerReason)) return reason;
  const names: string[] = [];
  for (const consumer of suffix.slice(0, -1).split(", ")) {
    const match = recognition
      ? /^(\S+) (\((?:LLM and text-to-speech|external turn control|hybrid turn control|no native caller transcript)\))$/.exec(consumer)
      : /^(\S+)$/.exec(consumer);
    if (!match || !Object.hasOwn(source.participants, match[1])) return reason;
    names.push(effectiveParticipantName(source, match[1]) + (match[2] ? " " + match[2] : ""));
  }
  return message + " Required by " + list.format(names) + ".";
}

export function providerDetail(source: FlowSource, issue: SourceIssue) {
  return issue.code === "provider_credential_unavailable" || issue.code === "provider_service_forbidden"
    ? namedConsumers(source, issue.reason, false) : issue.reason;
}

// Translate only complete, known validator templates. Keep additional server
// instructions and the underlying validation result intact.
export function missingModelMessage(source: FlowSource, catalog: ModelCatalog, issue: SourceIssue) {
  if (issue.code !== "missing_model_selection") return;
  const { reason, path } = issue;
  if (path.length === callerPath.length && callerPath.every((part, i) => path[i] === part)) {
    const guidance = "Choose a model in Call settings → Models → Speech-to-Text.";
    return {
      title: "Speech-to-text model is required for " + entryName(source),
      detail: reason === callerReason
        ? (guidance + " " + explainDependency(callerTranscription(source, catalog).agents)).trim()
        : namedConsumers(source, reason, true),
    };
  }
  const kind = path.at(-1);
  const model = kind && modelNames.get(kind);
  if (!model) return;
  const purpose = kind === "decisions" ? "guardrails" : "agent replies";
  const names: string[] = [];
  for (const sentence of reason.split(/(?<=\.) /)) {
    const key = sentence.split(" ")[0];
    if (sentence !== key + " requires " + kind + " for " + purpose + "." || source.participants[key]?.type !== "agent") return;
    names.push(effectiveParticipantName(source, key));
  }
  return {
    title: model + " is required for " + list.format(names),
    detail: kind === "decisions" ? "Choose a model to evaluate guardrail questions." : "Choose a model for agent replies.",
  };
}

export function recognitionWarning(source: FlowSource, catalog: ModelCatalog, issues: SourceIssue[]): ReviewFinding | undefined {
  const { key, selection } = callerSelection(source);
  if (!selection?.provider || !selection.model) return;
  const { agents, requirement } = callerTranscription(source, catalog);
  if (requirement !== "Required" || !agents.some(agent => agent.speech)) return;
  const override = key && source.participants[key]?.capabilities?.speech_to_text;
  const path = override ? ["participants", key, "capabilities", "speech_to_text"] : callerPath;
  if (issues.some(issue => path.every((part, i) => issue.path[i] === part) ||
    (issue.code === "missing_model_selection" && callerPath.every((part, i) => issue.path[i] === part)))) return;

  const models = catalog.speech_to_text?.[selection.provider];
  const model = Array.isArray(models) ? models.find(item => item.id === selection.model)?.name : undefined;
  const name = entryName(source);
  return {
    title: "Speech-to-text model is required for " + name,
    detail: (model ?? selection.model) + " is selected. " + explainDependency(agents),
    path, location: override ? "Flow source › " + name : "Call settings › Models",
    action: override ? "Show source" : "Show model settings",
  };
}
