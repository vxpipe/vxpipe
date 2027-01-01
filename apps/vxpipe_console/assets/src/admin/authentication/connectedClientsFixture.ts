import { useState } from "react";
import type { ConnectedClient } from "./authenticationApi";
import type { ConnectedClientsViewProps } from "./ConnectedClientsView";

export type ConnectionsScenario = "connected" | "empty" | "initial" | "loading" | "unavailable" | "revoke-failure" | "revoking" | "no-endpoint" | "long-client";

const mcpEndpoint = "https://voice.example.test/mcp";
const clients: ConnectedClient[] = [
  { public_id: "example-codex", client_name: "Codex", resource: mcpEndpoint, inserted_at: "2026-11-11T12:00:00Z", expires_at: "2026-12-11T12:00:00Z" },
  { public_id: "example-research", client_name: "Research assistant", resource: mcpEndpoint, inserted_at: "2026-11-06T12:00:00Z", expires_at: "2026-12-06T12:00:00Z" },
];

export function useConnectedClientsFixture(scenario: ConnectionsScenario = "connected"): ConnectedClientsViewProps {
  const [connections, setConnections] = useState(() => {
    if (scenario === "empty") return [];
    if (scenario === "long-client") return [{
      ...clients[0],
      client_name: "InternationalCustomerSupportAndOperationsResearchAssistant",
      resource: "https://voice-gateway-for-the-international-support-team.example.test/platform/mcp",
    }];
    return clients;
  });
  const [failed, setFailed] = useState(scenario === "unavailable");
  const error = "The request could not be completed. Try again.";
  return {
    mcpEndpoint: scenario === "no-endpoint" || scenario === "initial" || failed ? undefined : mcpEndpoint,
    connections: failed || scenario === "initial" || scenario === "loading" ? undefined : connections,
    loadError: failed ? error : undefined,
    onRetry: () => setFailed(false),
    onRevoke: async id => {
      if (scenario === "revoking") return new Promise<never>(() => {});
      if (scenario === "revoke-failure") return error;
      setConnections(items => items.filter(item => item.public_id !== id));
    },
  };
}
