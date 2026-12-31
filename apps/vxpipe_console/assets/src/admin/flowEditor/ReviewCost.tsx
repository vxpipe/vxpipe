import { ArrowRight } from "lucide-react";
import { Button } from "../components/ui/button";

export type PriceRow = {
  id: string;
  kind: string;
  model: string;
  savedId?: string;
  provider: string;
  agents: string[];
  rate?: string;
};
export type CostPreview = {
  range?: string;
  asOf?: string;
  illustrative?: boolean;
  explanation: string;
  groups: { label: string; models: PriceRow[] }[];
};

export function CostSummary({ cost, onAnalyze }: { cost: CostPreview; onAnalyze?: () => void }) {
  return <section className="review-cost">
    <h2>Estimated AI cost</h2>
    <strong>{cost.range ?? "Estimate unavailable"}</strong>
    <p>{cost.explanation}</p>
    {onAnalyze ? <Button variant="link" size="sm" onClick={onAnalyze}>
      View model prices <ArrowRight aria-hidden />
    </Button> : cost.range && <details>
      <summary>How we estimate</summary>
      <p>We use base rates to compare one minute with each agent handling the conversation. We count shared caller STT once.
        Where applicable, we assume 4,000 LLM input tokens, 250 LLM output tokens, 500 spoken characters and two Decisions checks with 120 input and 12 output tokens each.
        We exclude the Entry greeting, staff briefings, staff speech, phone charges, tools and storage. Actual usage will vary.</p>
    </details>}
    {cost.illustrative && <p className="review-disclaimer">Sample USD rates · {cost.asOf}</p>}
  </section>;
}

export function ModelPricing({ cost }: { cost: CostPreview }) {
  return <div className="review-pricing">
    <CostSummary cost={cost} />
    {cost.groups.length === 0 ? <p>No models selected.</p> :
      <table aria-label="Model pricing">
        <thead><tr><th>Capability</th><th>Model</th><th>Used by</th><th>Price (USD)</th></tr></thead>
        {cost.groups.map(group => <tbody key={group.label}>
          {group.models.map((row, i) => <tr key={row.id}>
            {i === 0 && <th scope="rowgroup" rowSpan={group.models.length}>{group.label}</th>}
            <td><b>{row.model}</b> {row.savedId && <span>{row.savedId}</span>} {row.provider && <span>{row.savedId && "· "}{row.provider}</span>}</td>
            <td className="review-users">{row.agents.join(", ")}</td>
            <td className="review-price">{row.rate ?? <span>Unknown</span>}</td>
          </tr>)}
        </tbody>)}
      </table>}
  </div>;
}
