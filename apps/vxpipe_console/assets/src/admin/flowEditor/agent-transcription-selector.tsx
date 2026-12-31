import { useContext, useEffect, useState, type ComponentProps } from "react";
import type { ModelCatalog } from "../modelCatalog";
import { AgentTranscriptionFieldView } from "./agent-transcription-field";
import { agentRecognizers, type RecognitionModels } from "./agent-recognizers";
import { ModelCatalogClientContext } from "./model-catalog-context";
import type { ModelCatalogClient } from "./model-catalog-client";

type Props = Omit<ComponentProps<typeof AgentTranscriptionFieldView>, "status" | "providers" | "retry"> & {
  streaming: boolean;
  catalog: ModelCatalog;
};
type Load = { client: ModelCatalogClient; attempt: number; providers: RecognitionModels; failed: boolean };

export function AgentTranscriptionField({ streaming, catalog, ...props }: Props) {
  const client = useContext(ModelCatalogClientContext);
  const [attempt, retry] = useState(0);
  const [result, setResult] = useState<Load>();
  useEffect(() => {
    if (!client) return;
    const controller = new AbortController();
    const { signal } = controller;
    async function load(client: ModelCatalogClient) {
      const providers: RecognitionModels = Object.create(null);
      let failed: boolean;
      try {
        const connected = await client.providers("speech_to_text", signal);
        const results = await Promise.allSettled(connected.map(async ({id}) => {
          providers[id] = await client.models(id, "speech_to_text", signal);
        }));
        failed = results.some(result => result.status === "rejected");
      } catch {
        failed = true;
      }
      if (!signal.aborted) setResult({client, attempt, providers, failed});
    }
    void load(client);
    return () => controller.abort();
  }, [client, attempt]);
  const current = result?.client === client && result?.attempt === attempt ? result : undefined;
  const models = client ? current?.providers : catalog.speech_to_text;
  return <AgentTranscriptionFieldView {...props} providers={agentRecognizers(models ?? {}, streaming)}
    status={client && !current ? "loading" : current?.failed ? "error" : "ready"}
    retry={() => retry(previous => previous + 1)} />;
}
