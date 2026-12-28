// Representative defaults captured from the backend catalog for stories and tests.
import fixture from "./fixtures/modelCatalog.json";
import { type ModelCatalog, type ModelVoices, parseModelCatalog } from "./modelCatalog";
export const modelCatalogFixture = parseModelCatalog(fixture);

const fishVoices: ModelVoices = { type: "free_text", parameter: "voice", default: "9a9cf47702da476aa4629e2506d4a857" };
export const fishSpeechCatalog: ModelCatalog = {
  ...modelCatalogFixture,
  speech_to_speech: {
    ...modelCatalogFixture.speech_to_speech,
    fish_audio: [
      { id: "realtime-1-mini", name: "Realtime1-Mini", default: true, voices: fishVoices, requires_llm: false },
      { id: "live-3", name: "Live 3", default: false, voices: fishVoices, requires_llm: true },
    ],
  },
};
