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
    const loadModels = async (kind: "speech_to_speech" | "speech_to_text", providers: string[]) => {
      if (!providers.length) return [];
      const available = new Set((await client.providers(kind)).map(({ id }) => id));
      // An absent provider has no authorized models. An absent catalog entry
      // would tell validation that the lookup is still pending.
      return Promise.all(providers.map(async id =>
        [id, available.has(id) ? await client.models(id, kind) : []] as const
      ));
    };
    return Promise.all([
      Promise.all(missing.map(async provider => [provider, await client.models(provider, "text_to_speech")] as const)),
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
