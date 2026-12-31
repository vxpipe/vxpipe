import { ArrowRight } from "lucide-react";
import { useId } from "react";
import { Button } from "../components/ui/button";
import { priceDate, type ScheduleDetails } from "./priceSchedule";

export type PriceRow = {
  id: string;
  kind: string;
  model: string;
  savedId?: string;
  provider: string;
  entireCall?: boolean;
  agents: string[];
  rate?: string;
  schedule?: ScheduleDetails;
};
export type CostPreview = {
  range?: string;
  asOf?: string;
  illustrative?: boolean;
  recurring?: boolean;
  dated?: boolean;
  explanation: string;
  groups: { label: string; models: PriceRow[] }[];
};

export function CostSummary({ cost, onAnalyze }: { cost: CostPreview; onAnalyze?: () => void }) {
  const headingId = useId();
  return <section className="review-cost" aria-labelledby={headingId}>
    <h2 id={headingId}>{cost.range ? "Estimated AI cost" : "Estimate unavailable"}</h2>
    {cost.range && <strong>{cost.range}</strong>}
    <p>{cost.explanation}</p>
    {onAnalyze ? <Button variant="link" size="sm" onClick={onAnalyze}>
      View model prices <ArrowRight aria-hidden />
    </Button> : cost.range && <details>
      <summary>How we estimate</summary>
      <p>To find the least and most expensive options, we price a minute with each agent’s full set of models.
        We count shared caller STT once.</p>
      {cost.recurring && <p>We include both peak and off-peak rates in the range.</p>}
      {cost.dated && <p>For dated price changes, {cost.illustrative && cost.asOf
        ? "this example uses " + priceDate(cost.asOf) + " in UTC."
        : "we use today’s UTC date."}</p>}
      <p>
        Where applicable, we assume 4,000 LLM input tokens, 250 LLM output tokens, 500 spoken characters and two Decisions checks with 120 input and 12 output tokens each.
        We exclude the Entry greeting, staff briefings, staff speech, phone charges, tools and storage. Actual usage will vary.</p>
    </details>}
    {cost.illustrative && cost.asOf && <p className="review-disclaimer">Sample USD rates · {priceDate(cost.asOf)}</p>}
  </section>;
}

function Price({ row }: { row: PriceRow }) {
  const { schedule, rate } = row;
  if (!schedule) return rate ?? <span>Unknown</span>;
  return <div className="review-schedule">
    {schedule.lines.length ? <>
      <small>Per 1M tokens</small>
      <dl>{schedule.lines.map(({ label, price }) => <div key={label}>
        <dt>{label}</dt><dd>{price}</dd>
      </div>)}</dl>
    </> : rate}
    <small>{schedule.timing}</small>
  </div>;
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
            <td className="review-model">
              <b>{row.model}</b> {row.provider && <span>{row.provider}</span>}{" "}
              {row.savedId && <small>{row.savedId}</small>}
            </td>
            <td className="review-users">
              {row.entireCall && "Entire call"}
              {row.entireCall && row.agents.length > 0 && " · "}
              {row.agents.length > 0 && <span>{row.agents.join(", ")}</span>}
            </td>
            <td className="review-price"><Price row={row} /></td>
          </tr>)}
        </tbody>)}
      </table>}
  </div>;
}
