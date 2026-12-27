/// <reference types="vite/client" />
import type { McpDirectoryEntry, McpRecipe } from "./listedMcp";
import type { SelectEndpoint } from "./listedDirectoryFixture";

type Definition = Pick<McpDirectoryEntry, "name" | "setup_notes" | "setup_url" | "documentation_url"> & {
  kind: string;
  connection: {
    endpoint: string | { type: "custom" } | SelectEndpoint;
    authentication?: McpRecipe;
  };
};

// Use the published copy and server addresses with the stories' offline responses.
const definitions = import.meta.glob<Definition>("../../../../../../integrations/*.json", { eager: true, import: "default" });
export const mcpCatalog = Object.fromEntries(Object.entries(definitions)
  .filter(([, definition]) => definition.kind === "mcp")
  .map(([path, definition]) => [path.split("/").pop()!.replace(/\.json$/, ""), definition]));

export function catalogOptions(oauth: boolean) {
  return Object.keys(mcpCatalog).filter(id => (mcpCatalog[id].connection.authentication?.type === "oauth2") === oauth);
}

export function catalogEntry(id: string, fixture: McpDirectoryEntry): McpDirectoryEntry {
  const { name, setup_notes, setup_url, documentation_url, connection } = mcpCatalog[id];
  return {
    ...fixture, integration_id: id, name, setup_notes, setup_url, documentation_url,
    endpoint: typeof connection.endpoint === "string" ? connection.endpoint : fixture.endpoint,
    authentication: connection.authentication ?? fixture.authentication,
  };
}
