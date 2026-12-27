import type { McpDirectoryEntry } from "./listedMcp";

type Guidance = Pick<McpDirectoryEntry, "setup_notes" | "setup_url" | "documentation_url">;

export function McpSetupGuidance({ guidance }: { guidance: Guidance }) {
  const { setup_notes, setup_url, documentation_url } = guidance;
  if (!setup_notes && !setup_url && !documentation_url) return null;

  return (
    <div className="mcp-guidance">
      {setup_notes && <p>{setup_notes}</p>}
      {(setup_url || documentation_url) && (
        <div className="mcp-resource-links">
          {setup_url && <a href={setup_url} target="_blank" rel="noopener noreferrer">Setup</a>}
          {documentation_url && <a href={documentation_url} target="_blank" rel="noopener noreferrer">Documentation</a>}
        </div>
      )}
    </div>
  );
}
