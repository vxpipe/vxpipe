import type { SourceDocument } from "./types";

export type ParticipantNode = {
  id: string;
  kind: "entry" | "agent" | "human";
  participantKey: string;
  locked: boolean;
};
export type TransferEdge = { id: string; source: string; target: string; locked: boolean };
export type ParticipantGraph = { nodes: ParticipantNode[]; edges: TransferEdge[]; parents: Map<string, string> };

export function projectGraph({ source }: SourceDocument): ParticipantGraph {
  const entry = source.incoming_call?.caller ?? source.outgoing_call?.callee ?? source.entry_caller ?? "";
  const handler = source.incoming_call?.handled_by ?? source.outgoing_call?.handled_by ?? source.entry_receiver ?? "";
  const ordered: string[] = [];
  const seen = new Set<string>([entry, "__entry__"]);
  const rawBackup = source.incoming_call?.phone_handler?.fallback;
  const backup = typeof rawBackup === "string" ? rawBackup : undefined;
  // The first breadth-first visit owns the card. Shared and return transfers
  // remain in the full edge list without adding a second copy to the tree.
  const parents = new Map<string, string>();
  const queue = (backup ? [handler, backup] : [handler]).map(key => ({ key, parent: "$entry" }));
  for (let index = 0; index < queue.length; index++) {
    const { key, parent } = queue[index]!;
    const participant = source.participants[key];
    if (seen.has(key) || (participant?.type !== "agent" && participant?.type !== "human")) continue;
    seen.add(key);
    ordered.push(key);
    parents.set(key, parent);
    if (participant.type === "agent" && Array.isArray(participant.transfers)) {
      for (const target of participant.transfers) queue.push({ key: target, parent: key });
    }
  }
  ordered.push(...Object.keys(source.participants).filter((key) => !seen.has(key)).sort());
  const agents = ordered.filter((key) => source.participants[key]?.type === "agent");
  const humans = ordered.filter((key) => source.participants[key]?.type === "human");
  const nodes: ParticipantNode[] = [
    { id: "$entry", kind: "entry", participantKey: entry, locked: true },
    ...agents.map((key): ParticipantNode => ({ id: key, kind: "agent", participantKey: key, locked: false })),
    ...humans.map((key): ParticipantNode => ({ id: key, kind: "human", participantKey: key, locked: false })),
  ];
  const edges: TransferEdge[] = handler && handler !== "__entry__" ? [{ id: "$entry-edge", source: "$entry", target: handler, locked: true }] : [];
  if (source.incoming_call?.phone_handler) {
    const targets = [handler, backup].filter((key): key is string => !!key && seen.has(key) && key !== entry && key !== "__entry__");
    const alternate = targets[1];
    if (alternate && alternate !== handler) edges.push({ id: "$entry-backup", source: "$entry", target: alternate, locked: true });
  }
  for (const key of agents) {
    const participant = source.participants[key];
    if (participant?.type !== "agent" || !Array.isArray(participant.transfers)) continue;
    for (const target of participant.transfers) {
      if (target === "__entry__") continue;
      edges.push({ id: `transfer:${key}:${target}`, source: key, target: target === entry ? "$entry" : target, locked: false });
    }
  }
  return { nodes, edges, parents };
}
