import { useEffect, useState } from "react";
import { ScopedServicesApp } from "./ScopedServicesApp";
import { OnboardingConnections, type OnboardingConnection } from "./admin/OnboardingConnections";
import { OnboardingServices, PlatformServicesStatus } from "./admin/OnboardingServices";
import { parseBindingDirectory, type BindingDirectory } from "./admin/serviceBindingsApi";
import { installedSetupProviders, type SetupProvider, type SetupServiceScope, type SetupTenant } from "./admin/setupCatalog";

type EditorProps = {
  csrfToken: string;
  fetchImpl: typeof fetch;
  onSessionExpired: () => void;
  onNavigate: (path: string) => void;
  onConnectionsChanged: (scope: SetupServiceScope) => void;
};

type Props = EditorProps & {
  tenant: SetupTenant;
  providers: SetupProvider[];
  connections: OnboardingConnection[];
  canEdit: boolean;
  canEditApplications: boolean;
  canEditPlatform: boolean;
};

export function OnboardingServiceControls({
  tenant, providers, connections, canEdit, canEditApplications, canEditPlatform, onConnectionsChanged, ...editor
}: Props) {
  const scope = { kind: "tenant", tenantKey: tenant.key, tenantName: tenant.name } as const;
  return <OnboardingServices tenantName={tenant.name} readOnly={!canEdit}
    tenant={<ScopedServicesApp {...editor} inline scope={scope} canEdit={canEdit}
      canEditApplications={canEditApplications} onConnectionsChanged={() => onConnectionsChanged(scope)}
      renderInventory={({ onManage }) => <OnboardingConnections scope="tenant" providers={providers}
        connections={connections} onManage={canEdit ? onManage : undefined} />} />}
    platform={canEditPlatform && <PlatformConnections {...editor} onConnectionsChanged={onConnectionsChanged} />} />;
}

// The tab mounts only for platform writers. An outage here must leave tenant setup usable.
function PlatformConnections({ onConnectionsChanged, ...editor }: EditorProps) {
  const { fetchImpl, onSessionExpired } = editor;
  const [revision, setRevision] = useState(0);
  const [directory, setDirectory] = useState<BindingDirectory | "loading" | "unavailable">("loading");

  useEffect(() => {
    const controller = new AbortController();
    const { signal } = controller;
    setDirectory("loading");
    async function load() {
      const response = await fetchImpl("/api/platform/services", {
        headers: { accept: "application/json" }, signal,
      });
      if (signal.aborted) return;
      if (response.status === 401) return onSessionExpired();
      if (!response.ok) throw new Error("Platform services unavailable");
      const next = parseBindingDirectory(await response.json(), { kind: "platform" });
      if (!signal.aborted) setDirectory(next);
    }
    load().catch(() => {
      if (!signal.aborted) setDirectory("unavailable");
    });
    return () => controller.abort();
  }, [fetchImpl, onSessionExpired, revision]);

  const reload = () => setRevision(value => value + 1);
  return <ScopedServicesApp {...editor} inline scope={{ kind: "platform" }} canEdit
    onConnectionsChanged={() => {
      reload();
      onConnectionsChanged({ kind: "platform" });
    }}
    renderInventory={({ onManage }) => {
      if (directory === "loading") return <PlatformServicesStatus />;
      if (directory === "unavailable") return <PlatformServicesStatus onRetry={reload} />;
      return <OnboardingConnections scope="platform" onManage={onManage} connections={directory.bindings}
        providers={installedSetupProviders(directory.providerCapabilities, directory.modelCatalog)} />;
    }} />;
}
