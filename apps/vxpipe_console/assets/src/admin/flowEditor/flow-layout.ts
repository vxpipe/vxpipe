import { MarkerType, type Edge, type Node } from "@xyflow/react";
import { arrangeFlow, type CanvasLayout } from "./flow-arrangement";
import { routeTransfers } from "./flow-edge-routes";
import { projectGraph } from "./graph";
import { effectiveParticipantName } from "./participant-names";
import { isTransferDestination } from "./participants";
import type { SourceDocument } from "./types";

export type FlowNodeData = {
  kind: "entry" | "agent" | "human";
  label: string;
  subtitle: string;
  route?: { primary: string; fallback: string };
  toolCount: number;
  variableCount: number;
  issueCount: number;
  readOnly: boolean;
};
export type CanvasNode = Node<FlowNodeData, "flowNode">;

type CanvasGraph = { nodes: Omit<CanvasNode, "position">[]; edges: Edge[]; parents: Map<string, string> };

export function positionCanvas(graph: CanvasGraph, layout: CanvasLayout = new Map()) {
  const positions = graph.nodes.some(node => !layout.get(node.id)?.position) ? arrangeFlow(graph, layout) : undefined;
  const nodes: CanvasNode[] = graph.nodes.map(node => ({
    ...node,
    position: layout.get(node.id)?.position ?? positions!.get(node.id)!,
    measured: layout.get(node.id)?.measured,
  }));
  return { nodes, edges: routeTransfers(nodes, graph.edges) };
}

export function canvasGraph(document: SourceDocument, selectedNodeId: string | null = null, issues: Record<string, number> = {}): CanvasGraph {
  const graph = projectGraph(document);
  const incoming = document.source.incoming_call;
  function summary(key: string) {
    const person = document.source.participants[key];
    const label = effectiveParticipantName(document.source, key);
    return person?.type === "human" && person.connection ? `${label} · ${Number.isFinite(person.connection.ring_timeout_ms) ? person.connection.ring_timeout_ms! / 1000 : 30}s` : label;
  }
  const route = incoming?.phone_handler ? {
    primary: summary(incoming.handled_by),
    fallback: !Object.hasOwn(incoming.phone_handler, "fallback") ? "End call"
      : typeof incoming.phone_handler.fallback === "string" && incoming.phone_handler.fallback
        ? summary(incoming.phone_handler.fallback) : "Choose a backup",
  } : undefined;
  const entryKey = graph.nodes[0]?.participantKey ?? "";
  const entryName = entryKey ? effectiveParticipantName(document.source, entryKey) : "Entry";
  const active = graph.nodes.some(node => node.id === selectedNodeId) ? selectedNodeId : null;
  const visibleEdges = graph.edges.filter(edge =>
    edge.locked || active === null || edge.source === active || edge.target === active
  );
  return {
    parents: graph.parents,
    nodes: graph.nodes.map((node) => {
      const participant = document.source.participants[node.participantKey];
      const agent = participant?.type === "agent" ? participant : undefined;
      return {
        id: node.id,
        type: "flowNode",
        selected: selectedNodeId === node.id,
        deletable: false,
        data: {
          kind: node.kind,
          route: node.kind === "entry" ? route : undefined,
          label: node.kind === "entry" ? "Entry" : effectiveParticipantName(document.source, node.participantKey),
          subtitle: node.kind === "entry" ? `${document.source.outgoing_call ? "Outgoing" : "Incoming"} · ${effectiveParticipantName(document.source, node.participantKey)}` : "",
          toolCount: Object.keys(agent?.tools ?? {}).length + (agent?.transfers?.length ? 1 : 0),
          variableCount: Object.entries(agent?.variable_permissions ?? {}).reduce((count, [key, permissions]) => {
            const sections = document.source.call_variables?.sections;
            const section = sections && Object.hasOwn(sections, key) ? sections[key] : undefined;
            return count + (permissions.some((permission) => permission === "write") ? Object.keys(section?.schema.properties ?? {}).length : 0);
          }, 0),
          issueCount: issues[node.id] ?? 0,
          readOnly: document.readOnly,
        },
      };
    }),
    edges: visibleEdges.map((edge) => {
      const sourceName = edge.source === "$entry" ? "Entry" : effectiveParticipantName(document.source, edge.source);
      const targetName = edge.target === "$entry" ? entryName : effectiveParticipantName(document.source, edge.target);
      const backup = edge.id === "$entry-backup";
      const accessible = backup ? `If unanswered, call ${targetName}` : edge.locked ? `Entry to ${targetName}` : `Transfer from ${sourceName} to ${targetName}`;
      const direction = edge.source === active ? "outgoing" : edge.target === active ? "incoming" : null;
      const outgoing = !edge.locked && direction === "outgoing";
      const stroke = outgoing ? "var(--foreground)" : direction ? "var(--primary)" : "var(--muted-foreground)";
      return {
        ...edge, type: "flowEdge", deletable: false, reconnectable: false, ariaLabel: accessible,
        markerEnd: { type: MarkerType.ArrowClosed, color: stroke, markerUnits: "userSpaceOnUse", width: 28, height: 28 },
        label: backup ? "If unanswered" : edge.locked ? (route ? "First" : undefined) : direction ?? "transfer",
        zIndex: direction ? 1 : 0,
        style: {
          stroke, strokeWidth: direction ? 3 : 1.5,
          strokeDasharray: backup ? "6 4" : outgoing ? "0 8" : undefined,
          strokeLinecap: outgoing ? "round" : undefined,
        },
        labelStyle: direction ? { fill: stroke, fontWeight: 600 } : { fill: "var(--foreground)" },
        labelBgStyle: { fill: "var(--background)" },
      };
    }),
  };
}

export function canConnectParticipants(document: SourceDocument, source: string, target: string): boolean {
  const targetKey = target === "$entry" ? projectGraph(document).nodes[0]!.participantKey : target;
  return !document.readOnly && target !== "$entry" && source !== targetKey && document.source.participants[source]?.type === "agent" && isTransferDestination(document.source, targetKey);
}

export const flowFitViewOptions = { padding: 0.3, minZoom: 0.1, maxZoom: 0.85 };
