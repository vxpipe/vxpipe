import { Building2, Layers } from "lucide-react";
import type { ReactNode } from "react";
import { Button } from "./Button";
import { Skeleton } from "./components/ui/skeleton";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "./components/ui/tabs";

export function PlatformServicesStatus({ onRetry }: { onRetry?: () => void }) {
  if (onRetry) return <div role="alert" className="flex flex-wrap items-center gap-3 text-sm">
    Could not load platform services. <Button onClick={onRetry}>Retry</Button>
  </div>;
  return <div role="status" aria-busy="true" aria-label="Loading platform services" className="onboarding-chips">
    {Array.from({ length: 8 }, (_, key) => <Skeleton key={key} aria-hidden
      className="h-[42px] bg-[var(--admin-soft)] motion-reduce:animate-none" />)}
  </div>;
}

export function OnboardingServices({ tenantName, tenant, platform, readOnly }: {
  tenantName: string;
  tenant: ReactNode;
  platform?: ReactNode;
  readOnly: boolean;
}) {
  const local = <>
    <p className="onboarding-scope-hint">
      {readOnly ? "Ask an administrator to connect services for this tenant."
        : <>These credentials apply only to <strong>{tenantName}</strong>.</>}
    </p>
    {tenant}
  </>;

  if (!platform) return local;
  return (
    <Tabs defaultValue="tenant" className="onboarding-scope">
      <TabsList aria-label="Connect services to">
        <TabsTrigger value="tenant"><Building2 aria-hidden />This tenant</TabsTrigger>
        <TabsTrigger value="platform"><Layers aria-hidden />Platform</TabsTrigger>
      </TabsList>
      <TabsContent value="tenant">{local}</TabsContent>
      <TabsContent value="platform">
        <p className="onboarding-scope-hint">
          <strong>All tenants</strong> inherit these services unless they use their own credentials.
        </p>
        {platform}
      </TabsContent>
    </Tabs>
  );
}
