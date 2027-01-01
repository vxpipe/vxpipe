import { useContext, useLayoutEffect, useRef } from "react";
import type { ModelCatalog } from "../modelCatalog";
import { agentSpeechModel } from "./validationPolicies";
import { applyJson } from "./json-edits";
import { ModelCatalogClientContext } from "./model-catalog-context";
import type { FlowSource, SourceDocument } from "./types";

function missingProviders(source: FlowSource, catalog: ModelCatalog, kind: "text_to_speech" | "speech_to_speech"): string[] {
  const selections = [
    source.defaults?.capabilities?.[kind],
    ...Object.values(source.participants).map(participant => participant.capabilities?.[kind]),
  ];
  const providers = selections.flatMap(selection => selection?.provider ? [selection.provider] : []);
  return [...new Set(providers)].filter(provider => !Object.hasOwn(catalog[kind] ?? {}, provider));
}

function missingAgentSttProviders(source: FlowSource, catalog: ModelCatalog): string[] {
  const providers = new Set<string>();
  for (const agent of Object.values(source.participants)) {
    if (agent?.type !== "agent" || !agentSpeechModel(source, agent, catalog)?.requires_output_stt) continue;
    const provider = agent.inherit_speech_to_text ? source.defaults?.capabilities?.speech_to_text?.provider : agent.capabilities?.speech_to_text?.provider;
    if (provider && !Object.hasOwn(catalog.speech_to_text ?? {}, provider)) providers.add(provider);
  }
  return [...providers];
}

function sameJson(left: unknown, right: unknown): boolean {
  if (left === right) return true;
  if (!left || !right || typeof left !== "object" || typeof right !== "object") return false;
  if (Array.isArray(left) !== Array.isArray(right)) return false;
  return Object.keys(left).length === Object.keys(right).length && Object.entries(left).every(([key, value]) =>
    Object.hasOwn(right, key) && sameJson(value, (right as Record<string, unknown>)[key])
  );
}

function unchangedDiagnosticVoice(id: string, before: FlowSource, after: FlowSource): boolean {
  if (id !== "morse_code" && id !== "morse_code_api") return false;
  const defaults = after.defaults?.capabilities?.text_to_speech;
  if (defaults?.provider === id && !sameJson(defaults, before.defaults?.capabilities?.text_to_speech)) return false;
  return Object.entries(after.participants).every(([key, participant]) => {
    const voice = participant.capabilities?.text_to_speech;
    return voice?.provider !== id || sameJson(voice, before.participants[key]?.capabilities?.text_to_speech);
  });
}

export function useApplyJson(
  document: SourceDocument, catalog: ModelCatalog, onChange: ((next: SourceDocument) => void) | undefined,
  open: boolean, participantKey?: string,
) {
  const client = useContext(ModelCatalogClientContext);
  const generation = useRef(0);
  useLayoutEffect(() => () => { generation.current++; }, [client, document.source, document.readOnly, open, participantKey]);

  return (text: string): void | Promise<void> => {
    if (!onChange) return;
    const next = applyJson(document, text, participantKey, catalog);
    const missing = missingProviders(next.source, catalog, "text_to_speech");
    const speech = missingProviders(next.source, catalog, "speech_to_speech");
    if (!client || (!missing.length && !speech.length && !missingAgentSttProviders(next.source, catalog).length)) {
      onChange(next);
      return;
    }
    const request = ++generation.current;
    const loadModels = async (kind: "text_to_speech" | "speech_to_speech" | "speech_to_text", providers: string[]) => {
      if (!providers.length) return [];
      // Disconnected commercial voices still have descriptors. Only unchanged
      // diagnostic voices can survive a hidden catalog without a direct lookup.
      const checkVisibility = new Set(providers.filter(id =>
        kind !== "text_to_speech" || unchangedDiagnosticVoice(id, document.source, next.source)
      ));
      const available = new Set(checkVisibility.size ? (await client.providers(kind)).map(({ id }) => id) : []);
      // An absent provider has no authorized models. An absent catalog entry
      // would tell validation that the lookup is still pending.
      return Promise.all(providers.map(async id =>
        [id, !checkVisibility.has(id) || available.has(id) ? await client.models(id, kind) : []] as const
      ));
    };
    return Promise.all([
      loadModels("text_to_speech", missing),
      loadModels("speech_to_speech", speech),
    ]).then(async ([entries, descriptors]) => {
      if (request !== generation.current) throw new Error("The document changed. Reopen its JSON before applying your edits.");
      const text_to_speech = { ...catalog.text_to_speech, ...Object.fromEntries(entries) };
      const speech_to_speech = { ...catalog.speech_to_speech, ...Object.fromEntries(descriptors) };
      const selected = { ...catalog, text_to_speech, speech_to_speech };
      const agentModels = await loadModels("speech_to_text", missingAgentSttProviders(next.source, selected));
      if (request !== generation.current) throw new Error("The document changed. Reopen its JSON before applying your edits.");
      const speech_to_text = { ...catalog.speech_to_text, ...Object.fromEntries(agentModels) };
      onChange(applyJson(document, text, participantKey, { ...selected, speech_to_text }));
    });
  };
}
