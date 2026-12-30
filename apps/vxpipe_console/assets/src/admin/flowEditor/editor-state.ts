import { retainParticipantFloor } from "./participant-names";
import { applySavedIds, copyEditableSource } from "./saved-question-ids";
import type { FlowPublication } from "../flowPublication";
import { stringifySourceJson } from "./source-json";
import { applyActionResult, emptyActionFeedback, feedbackAfterEdit, type EditorActionFeedback } from "./action-feedback";
import type { ActionFeedback, ActionResult, AuthoringError } from "./errorPresentation";
import { backendIssues, mergeBackendIssues } from "./issues";
import type { FlowSource, SourceDocument, SourceIssue } from "./types";
import { validateSource } from "./validation";
import { editedKeys, participantRenames, snapshotKeys, type ParticipantKeys, type ParticipantRenames } from "./participant-renames";
import type { OpenedVoiceSummaries, VoiceSummaries } from "./voice-summaries";
import type { ModelCatalog } from "../modelCatalog";
import { isDraftIssueCode, isPublishBlockingIssue } from "./draft-issues";
import { voiceSelectionIssues } from "./voice-validation";

export type SavedRevision = { flowId: string; revision: number; publishedRevision: number | null; publication?: FlowPublication };
export type EditorSnapshot = { document: SourceDocument; saved?: SavedRevision; voiceSummaries?: VoiceSummaries; validationErrors?: AuthoringError[]; validationWarnings?: ActionResult["validationWarnings"] };
export type EditorRequest = {
  id: number;
  action: "save" | "publish";
  source: FlowSource;
  flowId?: string;
  revision?: number;
  creationId?: string;
  publishAfterSave?: boolean;
  participantRenames?: ParticipantRenames;
};
export type EditorState = Omit<EditorSnapshot, "voiceSummaries" | "validationErrors"> & {
  savedSource?: FlowSource;
  openedVoiceSummaries?: OpenedVoiceSummaries;
  savedKeys: ParticipantKeys;
  openedKeys: ParticipantKeys;
  submittedKeys?: ParticipantKeys;
  uncertainCreation?: { source: FlowSource; keys: ParticipantKeys };
  recovering?: { action: EditorRequest["action"]; version: number };
  savedWarnings?: ActionResult["validationWarnings"];
  clientIssues: SourceIssue[];
  feedback: EditorActionFeedback;
  pending?: EditorRequest;
  unresolvedConflict?: ActionFeedback;
  reloadRequired?: ActionFeedback;
  editVersion: number;
  nextRequestId: number;
};
export type EditorResult = ActionResult & { flowId?: string; savedSource?: FlowSource; questionIdsUnavailable?: boolean; sessionExpired?: boolean };
export type EditorEvent =
  | { type: "edit"; document: SourceDocument; rename?: { previous: string; next: string } }
  | { type: "start"; action: "save" | "publish" }
  | { type: "complete"; id: number; result: EditorResult }
  | { type: "load"; snapshot: EditorSnapshot }
  | { type: "feedback"; feedback: ActionFeedback }
  | { type: "dismiss-toast" };

function recordingWarnings(warnings: ActionResult["validationWarnings"], source: FlowSource) {
  return warnings?.filter(warning => warning.code === "recording_unavailable" && source.media_policy?.record_audio);
}

export function createEditorState(snapshot: EditorSnapshot): EditorState {
  const { voiceSummaries, validationErrors, ...copy } = structuredClone(snapshot);
  copy.document = retainParticipantFloor(copy.document);
  const keys = snapshotKeys(copy.saved ? copy.document.source : undefined);
  const savedSource = copy.saved ? structuredClone(copy.document.source) : undefined;
  const openedVoiceSummaries = copy.saved && { flowId: copy.saved.flowId, revision: copy.saved.revision, summaries: voiceSummaries, source: savedSource };
  const clientIssues = validateSource(copy.document.source);
  const persisted = validationErrors?.length ? backendIssues(copy.document.source, { status: 200, validationErrors }) : [];
  const feedback = persisted.length ? { ...emptyActionFeedback(), backendIssues: persisted } : emptyActionFeedback();
  return { ...copy, savedSource, savedWarnings: copy.validationWarnings,
    validationWarnings: recordingWarnings(copy.validationWarnings, copy.document.source),
    savedKeys: keys, openedKeys: keys, openedVoiceSummaries,
    clientIssues, feedback, editVersion: 0, nextRequestId: 1 };
}

export function isDirty(state: EditorState): boolean {
  return !state.savedSource || !!participantRenames(state.savedKeys) ||
    stringifySourceJson(state.document.source) !== stringifySourceJson(state.savedSource);
}

export function editorReducer(state: EditorState, event: EditorEvent, catalog: ModelCatalog = {}): EditorState {
  switch (event.type) {
    case "load":
      // A confirmed reload invalidates pending work without recycling its ID.
      return { ...createEditorState(event.snapshot), nextRequestId: state.nextRequestId };
    case "edit":
      if (state.document.readOnly) return state;
      return { ...state, editVersion: state.editVersion + 1, document: retainParticipantFloor(event.document, state.document.participantKeyFloor),
        savedKeys: editedKeys(state.savedKeys, event.document.source, event.rename),
        openedKeys: editedKeys(state.openedKeys, event.document.source, event.rename),
        submittedKeys: state.submittedKeys && editedKeys(state.submittedKeys, event.document.source, event.rename),
        uncertainCreation: state.uncertainCreation && {
          source: state.uncertainCreation.source,
          keys: editedKeys(state.uncertainCreation.keys, event.document.source, event.rename),
        },
        validationWarnings: recordingWarnings(state.savedWarnings, event.document.source),
        clientIssues: validateSource(event.document.source),
        feedback: feedbackAfterEdit(state.feedback, state.document.source, event.document.source, [...validateSource(event.document.source), ...voiceSelectionIssues(event.document.source, catalog)]) };
    case "dismiss-toast":
      return { ...state, feedback: { ...state.feedback, toast: null } };
    case "feedback":
      return { ...state, feedback: { ...state.feedback, toast: event.feedback } };
    case "start":
      return startAction(state, event.action, catalog);
    case "complete":
      return completeAction(state, event.id, event.result, catalog);
  }
}

function startAction(state: EditorState, action: EditorRequest["action"], catalog: ModelCatalog): EditorState {
  const publishAfterSave = action === "publish" && (!state.saved || isDirty(state));
  if (state.pending || state.document.readOnly || state.reloadRequired || state.feedback.authoringDisabled || state.feedback.sessionExpired ||
    ((action === "save" || publishAfterSave) && state.feedback.saveDisabled)) return state;
  const issues = [...state.clientIssues, ...voiceSelectionIssues(state.document.source, catalog)];
  const blocking = action === "save"
    ? issues.filter((issue) => isDraftIssueCode(issue.code) === false)
    : mergeBackendIssues(issues, state.feedback.backendIssues ?? []).filter(isPublishBlockingIssue);
  if (blocking.length) return { ...state,
    feedback: applyActionResult(state.feedback, state.document.source, action, { clientIssues: blocking }) };
  // Reconcile exactly what might have committed before appending any new edits.
  if (state.uncertainCreation) {
    return { ...state, nextRequestId: state.nextRequestId + 1, submittedKeys: state.uncertainCreation.keys,
      recovering: { action, version: state.editVersion },
      pending: { id: state.nextRequestId, action: "save", source: state.uncertainCreation.source } };
  }
  const saving = publishAfterSave || action === "save";
  const renames = saving && participantRenames(state.savedKeys);
  return { ...state, nextRequestId: state.nextRequestId + 1, submittedKeys: saving ? snapshotKeys(state.document.source) : undefined,
    pending: { id: state.nextRequestId, action: publishAfterSave ? "save" : action,
      ...(publishAfterSave ? { publishAfterSave: true } : {}), source: copyEditableSource(state.document.source, true),
      flowId: state.saved?.flowId, revision: state.saved?.revision,
      ...(renames ? {participantRenames: renames} : {}) } };
}

function completeAction(state: EditorState, id: number, received: EditorResult, catalog: ModelCatalog): EditorState {
  const request = state.pending;
  if (!request || request.id !== id) return state;
  const flowId = received.flowId ?? request.flowId;
  const success = received.status !== undefined && received.status >= 200 && received.status < 300;
  const validRevision = Number.isSafeInteger(received.revision) && received.revision! > 0;
  const validIdentity = !!flowId && (!request.flowId || flowId === request.flowId);
  const validPublication = request.action !== "publish" || received.revision === request.revision;
  // Malformed success must not clear an unsaved draft or claim a revision was saved.
  const result = success && !(validRevision && validIdentity && validPublication) ? {} : received;
  const feedback = applyActionResult(state.feedback, state.document.source, request.action, result, request.source, [...state.clientIssues, ...voiceSelectionIssues(state.document.source, catalog)]);
  // Dismissing an error should not make a superseded revision eligible for a test.
  const unresolvedConflict = result.error?.code === "revision_conflict" ? feedback.toast ?? undefined
    : feedback.toast?.tone === "success" ? undefined : state.unresolvedConflict;
  const next: EditorState = { ...state, pending: undefined, submittedKeys: undefined,
    recovering: undefined, uncertainCreation: undefined, feedback, unresolvedConflict };
  if (feedback.toast?.tone !== "success") {
    const ambiguous = result.status === undefined || result.status >= 500 || result.status === 408;
    if (!request.flowId && request.action === "save" && ambiguous) {
      next.uncertainCreation = { source: request.source, keys: state.submittedKeys ?? snapshotKeys(request.source) };
    } else if (state.uncertainCreation && result.status !== 422) {
      // A retry can itself be rate limited before the server sees our receipt.
      next.uncertainCreation = state.uncertainCreation;
    }
    return next;
  }
  if (request.action === "save" || result.validationWarnings !== undefined) next.savedWarnings = result.validationWarnings;
  next.validationWarnings = recordingWarnings(next.savedWarnings, state.document.source);
  if (request.action === "save") {
    const saved = { flowId: flowId!, revision: received.revision!,
      publishedRevision: received.publication ? received.publication.revision : state.saved?.publishedRevision ?? null,
      ...(received.publication ? { publication: received.publication } : {}),
    };
    const savedKeys = state.submittedKeys ?? snapshotKeys(request.source);
    if (received.questionIdsUnavailable) {
      if (received.sessionExpired) {
        const expired = applyActionResult(feedback, request.source, "save", {status: 401});
        return { ...next, saved, savedKeys, savedSource: request.source, feedback: expired };
      }
      const reloadRequired: ActionFeedback = { tone: "error", persistent: true, action: "reload",
        message: "Draft saved. Reload to get the assigned guardrail question IDs before saving or publishing again." };
      return { ...next, saved, savedKeys, savedSource: request.source, reloadRequired, feedback: { ...feedback, toast: reloadRequired } };
    }
    // Publish the clicked snapshot, even if the user has edited again while saving.
    const savedSource = received.savedSource ? applySavedIds(request.source, received.savedSource, request.source) : request.source;
    const document = received.savedSource
      ? { ...state.document, source: applySavedIds(request.source, savedSource, state.document.source) }
      : state.document;
    const recovered = { ...next, document, savedKeys, savedSource, saved };
    if (state.recovering) {
      const { action, version } = state.recovering;
      return version === state.editVersion && (action === "publish" || isDirty(recovered))
        ? startAction(recovered, action, catalog) : recovered;
    }
    return { ...recovered,
      ...(request.publishAfterSave ? {
        nextRequestId: state.nextRequestId + 1,
        feedback: { ...feedback, toast: null },
        pending: { id: state.nextRequestId, action: "publish" as const, source: savedSource,
          flowId: saved.flowId, revision: saved.revision },
      } : {}) };
  }
  return { ...next, saved: { ...state.saved!,
    publishedRevision: received.publication ? received.publication.revision : request.revision!,
    ...(received.publication ? { publication: received.publication } : {}),
  } };
}
