import { useState } from "react";
import { effectiveParticipantName } from "./participant-names";
import type { ReviewScenario } from "./reviewDocument";
export { reviewDocument, type ReviewScenario } from "./reviewDocument";
import { reviewReport, reviewSummary, type ReviewReport } from "./reviewReport";
import type { ReviewFinding, ReviewProps } from "./FlowReview";
import { previewCost } from "./reviewCostFixtures";
import type { FlowSource, SourceIssue } from "./types";
import { modelCatalogFixture } from "../modelCatalogFixtures";

// These examples follow the editable fields of the appointment fixture only.
// They are not a second validator or a source of policy for production calls.
function exampleWarnings(source: FlowSource): ReviewFinding[] {
  const warnings: ReviewFinding[] = [];
  const desk = source.participants.desk;
  if (desk?.type !== "human") return [];
  const name = effectiveParticipantName(source, "desk");
  const ring = (desk.connection.ring_timeout_ms ?? 0) / 1000;
  const limit = (source.transfer_policy?.attempt_timeout_ms ?? 30000) / 1000;
  if (ring > limit) warnings.push({
    title: "Ring time exceeds the transfer limit",
    detail: name + " is set to ring for " + ring + " seconds. The entire transfer has " + limit + " seconds, including the briefing and acceptance.",
    location: name + " › Connection", action: "Show ring time", path: ["participants", "desk", "connection", "ring_timeout_ms"],
  });
  if (source.media_policy?.record_audio && desk.while_present?.record_audio === false) warnings.push({
    title: "Recording pauses for everyone", detail: "While " + name + " is on the call, all tracks are silenced, including the caller’s.",
    location: name + " › Media", action: "Show recording settings", path: ["participants", "desk", "while_present", "record_audio"],
  });
  return warnings;
}

export function useReviewFixture(scenario: ReviewScenario | undefined) {
  const [retried, setRetried] = useState(false);
  return (source: FlowSource, issues: SourceIssue[]) =>
    exampleReview(scenario, source, issues, previewCost(source, scenario), retried, () => setRetried(true));
}

function exampleReview(scenario: ReviewScenario | undefined, source: FlowSource, issues: SourceIssue[],
  cost: ReviewProps["cost"], retried: boolean, onRetry: () => void):
  ReviewReport {
  const report = reviewReport(source, modelCatalogFixture, issues, scenario === "recording" ? [{ code: "recording_unavailable" }] : []);
  const warnings = scenario === "loading" || (scenario === "failure" && !retried) ? report.warnings : [...report.warnings, ...exampleWarnings(source)];
  return {
    ...report, cost, warnings,
    summary: reviewSummary(issues, warnings),
    initialTab: ["cost", "partial", "unknown", "free", "noSpeechPrices"].includes(scenario ?? "") ? "cost" : "all",
    initialOpen: !["editor", "live", "rejection"].includes(scenario ?? ""),
    status: scenario === "loading" ? "loading" : scenario === "failure" && !retried ? "unavailable" : "ready",
    onRetry,
  };
}
