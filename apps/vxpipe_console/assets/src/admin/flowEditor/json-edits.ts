import { visit } from "jsonc-parser";
import { rewriteTransferRequirement } from "./participants";
import { editSource, editableSchemaVersions } from "./editSource";
import type { ModelCatalog } from "../modelCatalog";
import { DRAFT_ISSUE_CODES, isDraftIssueCode } from "./draft-issues";
import { parsePortableJson, parseSource } from "./source";
import type { Participant, SourceDocument } from "./types";
import { validateSource } from "./validation";
import { voiceSelectionIssues } from "./voice-validation";

export const draftIssueCodes: readonly string[] = DRAFT_ISSUE_CODES;

// lossless-json merges equal values before reporting duplicate keys.
// Inspect decoded names while each object still has all its entries.
function checkUniqueKeys(text: string) {
  const objects: Set<string>[] = [];
  visit(text, {
    onObjectBegin() { objects.push(new Set()); },
    onObjectProperty(key, _offset, _length, line) {
      const keys = objects.at(-1)!;
      if (keys.has(key)) throw new Error(`Duplicate JSON key “${key}” on line ${line + 1}. Choose a different key or remove the extra entry.`);
      keys.add(key);
    },
    onObjectEnd() { objects.pop(); },
  });
}

export function applyJson(document: SourceDocument, text: string, participantKey?: string, catalog?: ModelCatalog): SourceDocument {
  if (document.readOnly || !editableSchemaVersions.includes(document.source.schema_version)) throw new Error("This flow is read-only.");
  checkUniqueKeys(text);
  let next: SourceDocument;
  if (participantKey === undefined) {
    next = { ...document, ...parseSource(text) };
    if (next.source.schema_version !== document.source.schema_version) throw new Error("Keep the current schema_version when editing JSON.");
  } else {
    if (!Object.hasOwn(document.source.participants, participantKey)) throw new Error("This agent no longer exists. Copy your edits before discarding them.");
    const value = parsePortableJson(text, "participant");
    next = editSource(document, (source) => { source.participants[participantKey] = value as Participant; });
  }
  const previous = new Set(validateSource(document.source).map((issue) => JSON.stringify(issue)));
  const combined = [...validateSource(next.source), ...(catalog ? voiceSelectionIssues(next.source, catalog) : [])];
  const issues = combined.filter((issue) => !isDraftIssueCode(issue.code) && (participantKey === undefined ||
    (issue.path[0] === "participants" && issue.path[1] === participantKey) || !previous.has(JSON.stringify(issue))));
  if (issues.length) throw new Error(issues.slice(0, 5).map((issue) => `${issue.path.join(".") || "Flow"}: ${issue.reason}`).join("\n"));
  if (Boolean(next.source.outgoing_call) !== Boolean(document.source.outgoing_call)) throw new Error("Call direction cannot be changed. Create a new flow instead.");
  for (const [key, owner] of Object.entries(next.source.participants)) {
    const before = document.source.participants[key];
    if (before?.type !== "agent" || owner.type !== "agent") continue;
    for (const target of before.transfers ?? []) {
      if (!owner.transfers?.includes(target)) rewriteTransferRequirement(owner, target, null);
    }
  }
  return next;
}
