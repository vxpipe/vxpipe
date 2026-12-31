import type { PriceCatalog } from "./priceCatalog";
import type { ModelCatalog } from "../modelCatalog";
import { missingModelMessage, providerDetail, recognitionWarning } from "./reviewModelMessages";
import { isPublishBlockingIssue } from "./draft-issues";
import { locateIssue, type ValidationWarning } from "./errorPresentation";
import type { ReviewFinding, ReviewProps } from "./FlowReview";
import { modelPrices } from "./modelPrices";
import type { FlowSource, SourceIssue } from "./types";

export type ReviewReport = Pick<ReviewProps, "cost" | "errors" | "warnings" | "summary" |
  "initialTab" | "initialOpen" | "status" | "onRetry">;

function errorFinding(source: FlowSource, catalog: ModelCatalog, issue: SourceIssue): ReviewFinding {
  const { code, path, reason } = issue;
  const location = path.length ? locateIssue(source, path) : null;
  const label = location?.label;
  const action = label && location?.nodeId !== "$source" ? "Show " + label : "Show source";
  const model = missingModelMessage(source, catalog, issue);
  const display = model ?? { title: label ?? "Flow", detail: providerDetail(source, issue) };
  return { code, path, ...display, originalReason: reason, location: model && label ? label : "", action };
}

export function reviewSummary(issues: SourceIssue[], warnings: ReviewFinding[]): string {
  const advice = "Warnings are for information only. They won’t prevent you from saving or publishing this flow.";
  if (!issues.length) return warnings.length ? advice : "No errors or warnings found in this draft.";
  const errors = issues.some(isPublishBlockingIssue) ? "Resolve the errors before testing or publishing this draft."
    : "Save or publish to recheck these errors before testing.";
  return warnings.length ? errors + " " + advice : errors;
}

export function reviewReport(source: FlowSource, catalog: ModelCatalog, issues: SourceIssue[],
  validationWarnings: ValidationWarning[] = [], prices?: PriceCatalog, today?: string): ReviewReport {
  const errors = issues.map(issue => errorFinding(source, catalog, issue));
  const recognition = recognitionWarning(source, catalog, issues);
  const warnings = recognition ? [recognition] : [];
  const recording = validationWarnings.find(w => w.code === "recording_unavailable");
  if (recording && source.media_policy?.record_audio) warnings.push({
    title: "Recording unavailable",
    detail: recording.reason || "This installation cannot record audio. Calls can continue without a recording.",
    path: ["media_policy", "record_audio"], location: "Call settings › Media", action: "Show recording settings",
  });
  return {
    errors, warnings, summary: reviewSummary(issues, warnings), cost: modelPrices(source, catalog, prices, today),
    initialTab: "all", initialOpen: false, status: "ready", onRetry: () => {},
  };
}
