import { Check, Plus } from "lucide-react";
import { useRef, useState } from "react";
import { ServiceLogo } from "./ServiceLogo";
import { Tooltip, TooltipContent, TooltipProvider, TooltipTrigger } from "./components/ui/tooltip";
import {
  onboardingLabels, type ServiceCapability, type SetupConnection, type SetupProvider, type SetupProviderId,
} from "./setupCatalog";

type ServiceOption = Pick<SetupProvider, "id" | "name" | "capabilities">;
export type OnboardingConnection = Pick<SetupConnection, "provider" | "status"> & { name: string };

const tooltipLabels: Record<ServiceCapability, string> = {
  tts: "Text-to-Speech",
  stt: "Speech-to-Text",
  llm: onboardingLabels.llm,
  s2s: "Speech-to-Speech",
  decisions: onboardingLabels.decisions,
  telephony: onboardingLabels.telephony,
};
const tooltipOrder = Object.keys(tooltipLabels) as ServiceCapability[];

export function OnboardingConnections({ providers, connections, onManage, scope }: {
  scope: "tenant" | "platform";
  providers: ServiceOption[];
  connections: OnboardingConnection[];
  onManage?: (provider: SetupProviderId, bindingName?: string) => void;
}) {
  const available = providers.filter(provider =>
    !connections.some(binding => binding.provider === provider.id && binding.name === provider.id));
  return <>
    {onManage && available.length > 0 && <div className="onboarding-chips" aria-label="Add services">
      <TooltipProvider delayDuration={180}>
        {available.map(provider => <ServiceBadge key={provider.id} provider={provider} onAdd={onManage} />)}
      </TooltipProvider>
    </div>}
    {connections.length > 0 && <section aria-label="Connected services" className="onboarding-connections">
      <h3>{scope === "platform" ? "Platform connections" : "Tenant connections"}</h3>
      <ul>
        {connections.map(binding => {
          const provider = providers.find(item => item.id === binding.provider);
          const name = provider?.name ?? binding.provider;
          const label = binding.name === binding.provider ? name : `${name} · ${binding.name}`;
          const capabilities = provider?.capabilities.map(capability => onboardingLabels[capability]) ?? [];
          return <li key={`${binding.provider}:${binding.name}`}>
            <button type="button" aria-description={capabilities.join(", ")} disabled={!onManage} aria-label={`Review ${label}`}
              onClick={() => onManage?.(binding.provider, binding.name)}>
              <ServiceLogo name={name} provider={binding.provider} /><strong>{label}</strong>
              <span className="onboarding-capabilities">{capabilities.map(capability =>
                <span key={capability}>{capability}</span>)}</span>
              <span className="onboarding-connection-status">{binding.status === "connected" ? <><Check size={14} aria-hidden />Connected</> : binding.status === "invalid" ? "Needs attention" : "Unavailable"}</span>
            </button>
          </li>;
        })}
      </ul>
    </section>}
  </>;
}

function ServiceBadge({ provider, onAdd }: { provider: ServiceOption; onAdd: (id: SetupProviderId) => void }) {
  const trigger = useRef<HTMLButtonElement>(null);
  const [open, setOpen] = useState(false);

  function changeOpen(next: boolean) {
    const button = trigger.current;
    if (next && button && button.ownerDocument.activeElement === button) {
      // Wait for keyboard focus to scroll the button into view. Radix dismisses tooltips on scroll.
      requestAnimationFrame(() => {
        if (button.ownerDocument.activeElement === button) setOpen(true);
      });
    } else {
      setOpen(next);
    }
  }

  return (
    <Tooltip open={open} onOpenChange={changeOpen}>
      <TooltipTrigger asChild>
        <button ref={trigger} type="button" className="onboarding-chip"
          aria-label={`Add ${provider.name}`} onClick={() => onAdd(provider.id)}>
          <ServiceLogo name={provider.name} provider={provider.id} />
          {provider.name}<Plus size={14} aria-hidden />
        </button>
      </TooltipTrigger>
      {provider.capabilities.length > 0 && <TooltipContent side="top" sideOffset={6} collisionPadding={12}
        className="setup-service-tooltip onboarding-service-tooltip">
        <strong>Capabilities:</strong>
        <ul>
          {tooltipOrder.filter(key => provider.capabilities.includes(key)).map(key =>
            <li key={key}>{tooltipLabels[key]}</li>)}
        </ul>
      </TooltipContent>}
    </Tooltip>
  );
}
