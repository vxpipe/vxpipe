import { modelCatalogFixture } from "../modelCatalogFixtures";
import type { ModelCatalog } from "../modelCatalog";
import { editorStoryFixture } from "./editorFixtures";
import { recommendedSelection } from "./seed";

export const hydraCatalog: ModelCatalog = modelCatalogFixture;

export function hydraFixture(configured = true) {
  const document = structuredClone(editorStoryFixture);
  const recognizer = recommendedSelection(hydraCatalog, "speech_to_text", "mistral");
  document.source.defaults = { model_type: "speech_to_speech", capabilities: {
    speech_to_speech: recommendedSelection(hydraCatalog, "speech_to_speech", "smallest_ai"),
    speech_to_text: { ...recognizer, vad: true },
  } };
  document.source.participants.intake!.capabilities = configured ? { speech_to_text: recognizer } : {};
  return document;
}
