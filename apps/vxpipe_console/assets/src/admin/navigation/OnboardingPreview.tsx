import { useState } from "react";
import { OnboardingServiceControls } from "../../OnboardingServiceControls";
import { AdminLayoutContext } from "../AdminLayoutContext";
import type { Tenant } from "../authentication/types";
import { modelCatalogFixture } from "../modelCatalogFixtures";
import { OnboardingPage } from "../OnboardingPage";
import { parseBindingDirectory } from "../serviceBindingsApi";
import { coveredCapabilities, installedSetupProviders, type SetupConnection, type SetupServiceScope } from "../setupCatalog";
import { storySetupProviders } from "../stories/morseProviderFixture";
import { pendingResponse } from "../stories/pendingResponse";
import { tenantDirectoryFixture } from "../stories/tenantDirectoryFixture";

export type SetupFixture = {
  tenantKey?: string;
  provider: SetupConnection["provider"];
  name?: string;
  status?: SetupConnection["status"];
};

function bindings(services: SetupFixture[], tenantKey?: string) {
  return services.filter(service => service.tenantKey === tenantKey)
    .map(({ provider, name = provider, status = "connected" }) => ({ provider, name, status }));
}

const noop = () => undefined;

export function OnboardingPreview({
  tenant, namedTenant, connected, canEdit, canEditApplications, canEditPlatform, platformState, onChange, onDashboard,
}: {
  tenant: Tenant;
  namedTenant?: boolean;
  connected: SetupFixture[];
  canEdit: boolean;
  canEditApplications: boolean;
  canEditPlatform: boolean;
  platformState: "ready" | "loading" | "unavailable";
  onChange: (tenantKey: string | undefined, services: SetupFixture[]) => void;
  onDashboard: () => Promise<void>;
}) {
  const local = bindings(connected, tenant.key);
  const shared = bindings(connected);
  const [fetchImpl] = useState((): typeof fetch => {
    const providers = storySetupProviders().map(row => row.id);
    const seed = (rows: typeof local) => rows.map(row => ({ ...row, invalid: row.status === "invalid" }));
    const tenantApi = tenantDirectoryFixture({ tenant, providers, services: seed(local) });
    const platformApi = tenantDirectoryFixture({ platform: true, providers, services: seed(shared) });
    let unavailable = platformState === "unavailable";
    return async (input, init) => {
      if (!String(input).startsWith("/api/platform/")) return tenantApi(input, init);
      if (input === "/api/platform/services") {
        if (platformState === "loading") return pendingResponse(init?.signal);
        if (unavailable) {
          unavailable = false;
          return new Response(null, { status: 503 });
        }
      }
      return platformApi(input, init);
    };
  });

  const providers = installedSetupProviders(Object.fromEntries(storySetupProviders().map(provider => [
    provider.id, ["credential", ...provider.capabilities.map(capability => capability === "s2s" ? "sts" : capability)],
  ])), modelCatalogFixture);
  // A local binding masks the same shared name even if the override is invalid.
  const inherited = shared.filter(row => !local.some(item => item.provider === row.provider && item.name === row.name));
  const effective = [...local, ...inherited];

  async function refresh(scope: SetupServiceScope) {
    const response = await fetchImpl(scope.kind === "platform" ? "/api/platform/services" : `/api/tenants/${tenant.key}/service-bindings`);
    const next = parseBindingDirectory(await response.json(), scope);
    onChange(next.tenant?.key, next.bindings.map(({ provider, name, status }) => ({ provider, name, status })));
  }

  return <AdminLayoutContext.Provider value>
    <OnboardingPage mcpEndpoint="https://vxpipe.example/mcp" state={{
      namedTenant,
      tenant: { status: "ready", key: tenant.key, name: tenant.name },
      providers: [],
    }} onDashboard={onDashboard}
      serviceChecklist={coveredCapabilities(effective, providers, modelCatalogFixture)}
      serviceControls={<OnboardingServiceControls tenant={tenant} providers={providers} connections={local}
        canEdit={canEdit} canEditApplications={canEditApplications} canEditPlatform={canEditPlatform}
        csrfToken="fixture" fetchImpl={fetchImpl} onNavigate={noop} onSessionExpired={noop} onConnectionsChanged={refresh} />} />
  </AdminLayoutContext.Provider>;
}
