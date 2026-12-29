import { Check, ChevronDown, Circle } from "lucide-react";
import { useId, useState } from "react";
import { onboardingLabels, voiceCapabilities, type ServiceCapability } from "./setupCatalog";

export function OnboardingCapabilities({ covered }: { covered: ReadonlySet<ServiceCapability> }) {
  const [expanded, setExpanded] = useState(false);
  const heading = useId();
  const details = useId();
  const pipelineReady = voiceCapabilities.every(key => covered.has(key));
  const speechReady = covered.has("s2s");

  function item(capability: ServiceCapability) {
    const available = covered.has(capability);
    return (
      <li key={capability}>
        {available
          ? <span className="readiness-check"><Check size={12} strokeWidth={3} aria-hidden /></span>
          : <Circle className="readiness-missing" size={16} aria-hidden />}
        <span>{onboardingLabels[capability]}</span>
        <span className="sr-only">{available ? "Covered" : "Missing"}</span>
      </li>
    );
  }

  return (
    <aside className="onboarding-readiness" aria-labelledby={heading}>
      <h2 id={heading}>Capabilities</h2>
      <p>Checklist to help preview capabilities provided by services connected.</p>
      <button className="readiness-toggle" type="button" aria-expanded={expanded}
        aria-controls={details} onClick={() => setExpanded(!expanded)}>
        <span className="sr-only">{expanded ? "Hide" : "Show"} capabilities</span>
        <ChevronDown size={18} aria-hidden />
      </button>
      <div id={details} className="readiness-details" data-expanded={expanded} aria-live="polite">
        <ul className={speechReady && !pipelineReady ? "readiness-unused" : undefined}>
          {voiceCapabilities.map(item)}
        </ul>
        <div className="readiness-alternative">or</div>
        <ul className={pipelineReady && !speechReady ? "readiness-unused" : undefined}>
          {item("s2s")}
        </ul>
        <h3>Optional</h3>
        <ul>
          {item("decisions")}
          {item("telephony")}
        </ul>
      </div>
    </aside>
  );
}
