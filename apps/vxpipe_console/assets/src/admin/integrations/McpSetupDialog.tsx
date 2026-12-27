import { useState, type ComponentProps } from "react";
import { ArrowRight } from "lucide-react";
import { Button } from "../Button";
import { CustomMcpDialog } from "./CustomMcpDialog";
import { SelectField } from "./FormControls";
import { McpDialogView } from "./McpDialogView";
import { McpSetupGuidance } from "./McpSetupGuidance";
import type { EndpointSetup } from "./listedMcp";

export function McpSetupDialog({ setup, ...props }: ComponentProps<typeof CustomMcpDialog> & { setup?: EndpointSetup }) {
  const [choice, setChoice] = useState("");
  if (!setup || !props.tenantKey) return <CustomMcpDialog {...props} />;
  const title = `Connect ${setup.name}`;
  if (setup.type === "custom") {
    return <CustomMcpDialog {...props} setupTitle={title}
      endpointControl={<McpSetupGuidance guidance={setup.guidance} />} />;
  }
  const selector = <SelectField label={setup.label} hint={choice ? "Changing this selection clears entered credentials." : undefined} value={choice} onChange={setChoice}>
    <option value="" disabled>Choose an option</option>
    {setup.options.map(({ label, listing }) => <option key={listing.choice} value={listing.choice}>{label}</option>)}
  </SelectField>;
  const selected = setup.options.find(option => option.listing.choice === choice);
  // A new destination starts a clean form, including credentials and in-flight discovery.
  if (selected) return <CustomMcpDialog {...props} key={choice} listing={selected.listing} endpointControl={selector} />;
  return <McpDialogView title={title} busy={false} inherited={false} onClose={props.onClose}
    scope={{kind: "tenant", tenantKey: props.tenantKey, tenantName: props.tenantName ?? ""}}
    form={<div className="mcp-dialog-form">
      <div className="mcp-dialog-scroll"><section className="mcp-form-section">{selector}</section></div>
      <footer className="mcp-dialog-footer"><Button onClick={props.onClose}>Cancel</Button><Button disabled className="mcp-primary">Connect<ArrowRight size={15} aria-hidden /></Button></footer>
    </div>} />;
}
