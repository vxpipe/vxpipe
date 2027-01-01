import { modelCatalogFixture } from "../modelCatalogFixtures";
import type { ModelCatalog } from "../modelCatalog";
import { editorStoryFixture } from "./editorFixtures";
import { recommendedSelection } from "./seed";

export const hydraCatalog: ModelCatalog = modelCatalogFixture;

export const savedVoxtral30 = { provider: "mistral", model: "voxtral-mini-transcribe-realtime-3-0" } as const;

export function hydraFixture(configured = true, recognizer = recommendedSelection(hydraCatalog, "speech_to_text", "mistral")) {
  const document = structuredClone(editorStoryFixture);
  document.source.defaults = { model_type: "speech_to_speech", capabilities: {
    speech_to_speech: recommendedSelection(hydraCatalog, "speech_to_speech", "smallest_ai"),
    speech_to_text: { ...recognizer, vad: true },
  } };
  document.source.participants.intake!.capabilities = configured ? { speech_to_text: recognizer } : {};
  return document;
}
