import { useEffect, useRef, useState } from "react";
import { Plug } from "lucide-react";
import { PlatformMcpSetup } from "../PlatformMcpSetup";
import { Skeleton } from "../components/ui/skeleton";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "../components/ui/tabs";
import { SetupDialog } from "../SetupDialog";
import { Button } from "../Button";
import { FormMessage } from "./FormField";
import type { ConnectedClient } from "./authenticationApi";

export type ConnectedClientsViewProps = {
  connections?: ConnectedClient[];
  loadError?: string;
  onRetry: () => void;
  onRevoke: (id: string) => Promise<string | undefined>;
  headingLevel?: 1 | 2;
  mcpEndpoint?: string;
  onManage?: () => void;
};

export function ConnectedClientsView({
  connections, loadError, onRetry, onRevoke, headingLevel = 2, mcpEndpoint, onManage,
}: ConnectedClientsViewProps) {
  const [actionError, setActionError] = useState<string>();
  const [pending, setPending] = useState<string>();
  const [notice, setNotice] = useState<string>();
  const [proposed, setProposed] = useState<ConnectedClient>();
  const revokeTrigger = useRef<HTMLButtonElement | null>(null);
  const noticeRef = useRef<HTMLParagraphElement>(null);
  useEffect(() => {
    if (proposed) return;
    // The trigger is inert until the dialog has finished unmounting.
    if (notice) noticeRef.current?.focus();
    else revokeTrigger.current?.focus();
    revokeTrigger.current = null;
  }, [notice, proposed]);
  const page = headingLevel === 1;
  const ClientHeading = page ? "h2" : "h3";

  async function revoke(connection: ConnectedClient) {
    if (pending) return;
    setPending(connection.public_id);
    setActionError(undefined);
    const error = await onRevoke(connection.public_id);
    setPending(undefined);
    if (error) {
      setActionError(error);
      return;
    }
    setProposed(undefined);
    setNotice(`Access revoked for ${connection.client_name}. Connect again from the client to restore access.`);
  }

  function cancelRevoke() {
    setProposed(undefined);
    setActionError(undefined);
  }

  const loadingPage = page && !connections && !loadError && !mcpEndpoint;

  const panel = (
    <section
      aria-label="Connected clients"
      aria-busy={!connections && !loadError || undefined}
      className={page ? "access-connections access-connections-page" : "access-connections"}
    >
      {!page && <div className="access-section-heading">
        <h2>Connected clients</h2>
        {onManage ? <a className="access-connections-manage" href="#/account/connections" onClick={(event) => { event.preventDefault(); onManage(); }}>Manage connected clients</a> : null}
      </div>}
      <p className="access-muted max-w-[74ch]">MCP clients such as coding agents can use Platform MCP to act on your behalf. Revoke access to prevent further requests from a client.</p>
      {loadError ? <div className="mt-4 space-y-3"><FormMessage error>{loadError}</FormMessage><Button onClick={onRetry}>Retry</Button></div> : null}
      {!connections && !loadError ? <ConnectionsLoading /> : null}
      {connections?.length === 0 ? <p className="access-muted mt-6">No connected clients.</p> : null}
      {notice ? <p className="access-message access-revoked" role="status" tabIndex={-1} ref={noticeRef}>{notice}</p> : null}
      <ul className="access-connection-list">
        {connections?.map((connection) => (
          <li key={connection.public_id}>
            <Plug className="access-connection-icon" size={22} aria-hidden />
            <div className="access-connection-info">
              <ClientHeading>{connection.client_name}</ClientHeading>
              <p className="access-muted access-connection-resource">{connection.resource}</p>
              <p className="access-muted">Connected {date(connection.inserted_at)} · Expires {date(connection.expires_at)}</p>
            </div>
            <Button
              className="access-revoke"
              disabled={pending !== undefined}
              aria-label={`Revoke access for ${connection.client_name}`}
              onClick={(event) => {
                revokeTrigger.current = event.currentTarget;
                setNotice(undefined);
                setProposed(connection);
              }}
            >
              {pending === connection.public_id ? "Revoking…" : "Revoke access"}
            </Button>
          </li>
        ))}
      </ul>
    </section>
  );

  const content = (
    <>
      <div inert={proposed ? true : undefined}>
        {page && <h1>Platform MCP</h1>}
        {loadingPage ? <ConnectionsLoading label="Loading Platform MCP…" /> : page ? (
          <Tabs defaultValue={mcpEndpoint ? "setup" : "connections"} className="mt-4 gap-5">
            <TabsList variant="line" aria-label="Platform MCP" className="w-full justify-start gap-4 border-b border-[var(--admin-line)] px-0 group-data-[orientation=horizontal]/tabs:h-11">
              <TabsTrigger className="flex-none px-1" value="setup">Setup</TabsTrigger>
              <TabsTrigger className="flex-none px-1" value="connections">Connections</TabsTrigger>
            </TabsList>
            <TabsContent value="setup">
              {mcpEndpoint
                ? <PlatformMcpSetup endpoint={mcpEndpoint} className="min-w-0" />
                : <p className="access-muted">Platform MCP setup is unavailable on this installation.</p>}
            </TabsContent>
            <TabsContent value="connections">{panel}</TabsContent>
          </Tabs>
        ) : panel}
      </div>
      {proposed ? <SetupDialog title={`Revoke access to ${proposed.client_name}?`} busy={pending !== undefined} initialFocusSelector="[data-revoke-cancel]" onClose={cancelRevoke}>
        <div className="access-revoke-confirm">
          <p>{proposed.client_name} will no longer be able to access VxPipe on your behalf. To restore access, connect again from the client.</p>
          {actionError ? <FormMessage error>{actionError}</FormMessage> : null}
          <div className="access-actions">
            <Button data-revoke-cancel disabled={pending !== undefined} onClick={cancelRevoke}>Cancel</Button>
            <Button className="access-danger" disabled={pending !== undefined} onClick={() => { void revoke(proposed); }}>{pending ? "Revoking…" : "Revoke access"}</Button>
          </div>
        </div>
      </SetupDialog> : null}
    </>
  );
  return page ? <main className="access-page access-clients-page" aria-busy={loadingPage || undefined}>{content}</main> : content;
}

function ConnectionsLoading({ label = "Loading connections…" }: { label?: string }) {
  return (
    <div role="status" className="mt-4">
      <span className="sr-only">{label}</span>
      {[0, 1].map(row => <div key={row} aria-hidden="true" className="flex items-center gap-6 py-4">
        <Skeleton className="size-5 motion-reduce:animate-none" />
        <div className="flex-1 space-y-2">
          <Skeleton className="h-4 w-28 motion-reduce:animate-none" />
          <Skeleton className="h-3 w-2/3 max-w-64 motion-reduce:animate-none" />
          <Skeleton className="h-3 w-full max-w-80 motion-reduce:animate-none" />
        </div>
        <Skeleton className="hidden h-9 w-32 motion-reduce:animate-none sm:block" />
      </div>)}
    </div>
  );
}

function date(value: string): string {
  return new Date(value).toLocaleDateString(undefined, { year: "numeric", month: "short", day: "numeric" });
}
