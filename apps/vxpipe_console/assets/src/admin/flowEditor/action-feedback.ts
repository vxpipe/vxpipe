import { actionOutcome, type ActionFeedback, type ActionResult } from "./errorPresentation";
import { recheckedOnPublish } from "./draft-issues";
import { backendIssue, backendIssues, mergeBackendIssues, retainBackendIssue } from "./issues";
import type { FlowSource, SourceIssue } from "./types";
export type EditorActionFeedback = {
  toast: ActionFeedback | null;
  backend?: SourceIssue;
  backendIssues?: SourceIssue[];
  saveDisabled: boolean;
  authoringDisabled: boolean;
  sessionExpired: boolean;
};
export function emptyActionFeedback(): EditorActionFeedback {
  return { toast: null, saveDisabled: false, authoringDisabled: false, sessionExpired: false };
}
function retainAll(issues: SourceIssue[], previous: FlowSource, next: FlowSource, nextClientIssues?: SourceIssue[]): SourceIssue[] {
  return issues.flatMap((issue) => {
    const retained = retainBackendIssue(issue, previous, next, nextClientIssues);
    return retained ? [retained] : [];
  });
}
export function applyActionResult(previous: EditorActionFeedback, current: FlowSource, action: "save" | "publish", result: ActionResult, submitted = current, currentClientIssues?: SourceIssue[]): EditorActionFeedback {
  const listed = backendIssues(current, result);
  const explicitList = result.error?.validationErrors ?? result.validationErrors;
  const hasList = !!explicitList?.length;
  const first = listed[0];
  const redact = hasList && listed.some(item => item.unrecognized || item.code === "private_flow_material");
  const toast = actionOutcome(current, action, redact && result.error
    ? { ...result, error: { code: result.error.code, reason: first.reason, path: first.path } } : result);
  const success = toast.tone === "success";
  const rechecked = (item: SourceIssue) => recheckedOnPublish(item.code) || item.unrecognized;
  const old = previous.backendIssues ?? (previous.backend ? [previous.backend] : []);
  const retained = retainAll(listed, submitted, current, currentClientIssues);
  // Only an authoritative list replaces other fields. A singleton rejection
  // says nothing about a previous failure on an unrelated field.
  const replace = hasList || (action === "save" && success);
  const backendIssuesRetained = replace ? retained : success ? old.filter(item => !rechecked(item))
    : mergeBackendIssues(old, retained);
  const issue = backendIssue(current, result);
  const backend = replace ? undefined : issue ? retainBackendIssue(issue, submitted, current, currentClientIssues)
    : success && previous.backend && rechecked(previous.backend) ? undefined : previous.backend;
  return { toast, backend, ...(backendIssuesRetained?.length ? { backendIssues: backendIssuesRetained } : {}),
    saveDisabled: previous.saveDisabled || !!toast.disableSave,
    authoringDisabled: previous.authoringDisabled || !!toast.disableAuthoring,
    sessionExpired: previous.sessionExpired || !!toast.sessionExpired,
  };
}
export function feedbackAfterEdit(previous: EditorActionFeedback, before: FlowSource, next: FlowSource, nextClientIssues?: SourceIssue[]): EditorActionFeedback {
  const hadList = !!previous.backendIssues?.length;
  const backendIssues = previous.backendIssues?.length ? retainAll(previous.backendIssues, before, next, nextClientIssues) : previous.backendIssues;
  const retained = retainBackendIssue(previous.backend, before, next, nextClientIssues);
  // A populated draft list replaces the top-level aggregate for field fallback.
  const backend = hadList && previous.backend?.code === "flow_not_publishable" ? undefined : retained;
  return { ...previous, backend, ...(backendIssues?.length ? { backendIssues } : { backendIssues: undefined }) };
}
