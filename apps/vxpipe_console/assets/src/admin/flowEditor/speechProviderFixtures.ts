import type { ModelCatalog } from "../modelCatalog";
import { modelCatalogFixture as catalog } from "../modelCatalogFixtures";
import { newFlow } from "./seed";

// A tenant with Rime, Soniox and Smallest.ai connected and diagnostics off.
export const connectedSpeech: ModelCatalog = {
  llm: { google: catalog.llm!.google! },
  text_to_speech: { rime: catalog.text_to_speech!.rime! },
  speech_to_text: { soniox: catalog.speech_to_text!.soniox! },
  speech_to_speech: { smallest_ai: catalog.speech_to_speech!.smallest_ai! },
};
export const diagnosticSpeech: ModelCatalog = {
  ...connectedSpeech,
  text_to_speech: {
    ...connectedSpeech.text_to_speech,
    morse_code: catalog.text_to_speech!.morse_code!,
    morse_code_api: catalog.text_to_speech!.morse_code_api!,
  },
  speech_to_text: {
    ...connectedSpeech.speech_to_text,
    morse_code: catalog.speech_to_text!.morse_code!,
    morse_code_api: catalog.speech_to_text!.morse_code_api!,
  },
  speech_to_speech: { ...connectedSpeech.speech_to_speech, morse_code: catalog.speech_to_speech!.morse_code! },
};
export const savedDiagnosticDefaults = newFlow(diagnosticSpeech, { direction: "incoming" }).source.defaults;
