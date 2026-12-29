import type { CallDetailsReader, CallDetailsSnapshot, CallDetailsTimelineEntity } from "@vxpipe/core";

// Console returns the timeline in history order. A transfer key gets its
// outcome when the transfer settles, so a millisecond tie can place the
// transfer first. Move only that key, preserving the original fact sequence.
function orderKeys(timeline: CallDetailsSnapshot["timeline"]) {
  const keys = new Map<string, {index: number; entity: CallDetailsTimelineEntity}>();
  timeline.forEach((entity, index) => {
    if (entity.kind === "activity" && entity.value.keypad) {
      keys.set(entity.value.keypad.eventId, {index, entity});
    }
  });
  if (!keys.size) return timeline;
  const moved = new Set<number>();
  const ordered: CallDetailsTimelineEntity[] = [];
  timeline.forEach((item, index) => {
    if (moved.has(index)) return;
    const trigger = item.kind === "activity" && item.value.trigger;
    if (trigger && trigger.type === "dtmf") {
      const match = keys.get(trigger.eventId);
      if (match && match.index > index && !moved.has(match.index) && match.entity.kind === "activity") {
        const {keypad, occurredAt} = match.entity.value;
        if (keypad?.pressedBy === trigger.pressedBy && keypad.key === trigger.key &&
            Date.parse(occurredAt) === Date.parse(item.value.occurredAt)) {
          moved.add(match.index);
          ordered.push(match.entity);
        }
      }
    }
    ordered.push(item);
  });
  return ordered;
}

function display(snapshot: CallDetailsSnapshot) {
  const timeline = orderKeys(snapshot.timeline);
  if (snapshot.call.state !== "ended" && snapshot.call.state !== "failed") return {...snapshot, timeline};
  return {
    ...snapshot,
    timeline: timeline.filter(item => item.kind !== "message" || item.value.state !== "streaming"),
    participants: snapshot.participants.map(item =>
      item.value.state === "speaking" || item.value.state === "listening"
        ? {...item, value: {...item.value, state: "left" as const}} : item),
  };
}

// The private observer only supplies full, authorized baselines, never deltas.
export function dialerReader(initial: CallDetailsSnapshot, serverTime: number) {
  // Estimate elapsed time from observation at the server, independently of
  // the conservative lease deadline. A slower response cannot rewind a call.
  let offset = serverTime - Date.now();
  function elapsed(value: CallDetailsSnapshot): CallDetailsSnapshot {
    const {call} = value;
    if (call.state !== "running") return value;
    const durationMs = Math.max(0, Date.now() + offset - Date.parse(call.startedAt ?? call.createdAt));
    return {...value, call: {...call, durationMs}};
  }
  let snapshot = elapsed(display(initial));
  const subscribers = new Set<() => void>();
  const details: CallDetailsReader = {
    getSnapshot: () => snapshot,
    subscribe(listener) {
      subscribers.add(listener);
      return () => subscribers.delete(listener);
    },
  };
  function publish(next: CallDetailsSnapshot) {
    snapshot = next;
    subscribers.forEach(listener => listener());
  }
  const tick = () => publish(elapsed(snapshot));
  function replace(next: CallDetailsSnapshot, observedAt?: number) {
    if (observedAt !== undefined) offset = Math.max(offset, observedAt - Date.now());
    publish(elapsed(display(next)));
  }
  return { details, tick, replace };
}
