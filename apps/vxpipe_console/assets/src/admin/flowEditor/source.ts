import { parseSourceJson, parseSourceNumber, stringifySourceJson } from "./source-json";
import type { FlowSource, SourceDocument } from "./types";

/** Preserve the integer-token contract even when a JSON float rounds to a JS integer. */
export function parsePortableJson(json: string, scope: "participant" | "flow"): unknown {
  let hasIntegerValuedFloat = false;
  let source: unknown;
  try {
    source = parseSourceJson(json, (token) => {
      const value = parseSourceNumber(token);
      if (Number.isInteger(value) && /[.eE]/.test(token)) hasIntegerValuedFloat = true;
      return value;
    });
  } catch {
    throw new Error("Enter valid JSON before applying changes.");
  }
  if (record(source)) {
    if (scope === "participant") normalizeModelFields(source);
    else {
      normalizeModelFields(source.defaults);
      if (record(source.participants)) Object.values(source.participants).forEach(normalizeModelFields);
    }
  }
  if (!hasIntegerValuedFloat) return source;

  const float = Symbol("JSON float");
  const tokens = parseSourceJson(json, (token) => /[.eE]/.test(token) ? float : token);
  if (!record(tokens)) return source;
  if (scope === "flow" && tokens.participant_key_sequence === float) {
    throw new Error("participant_key_sequence must be a JSON integer.");
  }
  const participants = scope === "participant" ? [tokens] : record(tokens.participants) ? Object.values(tokens.participants) : [];
  for (const participant of participants) {
    if (!record(participant)) continue;
    if (participant.type === "entry" && participant.wait_for_key_ms === float) {
      throw new Error("wait_for_key_ms must be a JSON integer.");
    }
    if (!Array.isArray(participant.prompt_mentions)) continue;
    for (const [index, mention] of participant.prompt_mentions.entries()) {
      if (!record(mention)) continue;
      for (const offset of ["start", "end"]) {
        if (mention[offset] === float) throw new Error(`prompt_mentions.${index}.${offset} must be a JSON integer.`);
      }
    }
  }
  return source;
}

function normalizeModelFields(owner: unknown) {
  if (!record(owner) || !record(owner.capabilities)) return;
  const fields = owner.capabilities;
  for (const kind of ["speech_to_text", "text_to_speech", "speech_to_speech"]) {
    const selection = fields[kind];
    if (record(selection) && selection.provider === "morse") selection.provider = "morse_code";
  }
  if (!Object.hasOwn(fields, "model_inference")) return;
  if (Object.hasOwn(fields, "llm")) throw new Error("capabilities.llm is duplicated.");
  fields.llm = fields.model_inference;
  delete fields.model_inference;
}

export function parseSource(json: string): SourceDocument {
  const source = parsePortableJson(json, "flow");
  if (!record(source) || !record(source.participants)) {
    throw new Error("The flow must be an object with a `participants` field.");
  }
  if (source.schema_version !== "20261128.01") {
    throw new Error("The flow schema version must be 20261128.01.");
  }
  return {
    source: source as FlowSource,
    readOnly: false,
  };
}

export function serializeSource(document: SourceDocument): string {
  return stringifySourceJson(document.source, 2)!;
}

function record(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}
