import { useContext, useLayoutEffect, useRef } from "react";
import type { ModelCatalog } from "../modelCatalog";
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
    if (!client || (!missing.length && !speech.length)) {
      onChange(next);
      return;
    }
    const request = ++generation.current;
    const speechModels = async () => {
      if (!speech.length) return [];
      const available = await client.providers("speech_to_speech");
      return Promise.all(available.filter(({ id }) => speech.includes(id)).map(async ({ id }) =>
        [id, await client.models(id, "speech_to_speech")] as const
      ));
    };
    return Promise.all([
      Promise.all(missing.map(async provider => [provider, await client.models(provider, "text_to_speech")] as const)),
      speechModels(),
    ]).then(([entries, descriptors]) => {
      if (request !== generation.current) throw new Error("The document changed. Reopen its JSON before applying your edits.");
      const text_to_speech = { ...catalog.text_to_speech, ...Object.fromEntries(entries) };
      const speech_to_speech = { ...catalog.speech_to_speech, ...Object.fromEntries(descriptors) };
      onChange(applyJson(document, text, participantKey, { ...catalog, text_to_speech, speech_to_speech }));
    });
  };
}
