import { graphlib, layout } from "@dagrejs/dagre";
import type { Dimensions, NodeChange, XYPosition } from "@xyflow/react";

export const FLOW_NODE_WIDTH = 320;
export const COLUMN_GAP = 80;
const ROW_GAP = 120;

type Arrangement = { parents: Map<string, string>; nodes: { id: string }[] };
type Placement = { position?: XYPosition; measured?: Dimensions };
export type CanvasLayout = Map<string, Placement>;

export function arrangeFlow({ parents, nodes }: Arrangement, sizes: CanvasLayout) {
  const positions = new Map<string, XYPosition>();
  function place(ids: string[], offset: XYPosition, parent: (id: string, index: number) => string | undefined) {
    const graph = new graphlib.Graph()
      .setGraph({ rankdir: "TB", rankalign: "top", nodesep: COLUMN_GAP, ranksep: ROW_GAP })
      .setDefaultEdgeLabel(() => ({}));
    ids.forEach((id, index) => {
      const size = sizes.get(id)?.measured ?? { width: FLOW_NODE_WIDTH, height: 100 };
      graph.setNode(id, { ...size });
      const from = parent(id, index);
      if (from) graph.setEdge(from, id);
    });
    // Preserve the flow's destination order, including primary before fallback.
    layout(graph, { disableOptimalOrderHeuristic: true });
    for (const id of ids) {
      const { x, y, width, height } = graph.node(id);
      positions.set(id, { x: offset.x + x - width / 2, y: offset.y + y - height / 2 });
    }
    return graph.graph().width;
  }

  // Only arrange the tree on open or Arrange. During editing, append new cards
  // below any existing cards occupying the side column, including dragged ones.
  const fixed = nodes.filter(node => sizes.get(node.id)?.position);
  const right = fixed.length
    ? Math.max(...fixed.filter(n => n.id === "$entry" || parents.has(n.id)).map(n => {
        const card = sizes.get(n.id)!;
        return card.position!.x + (card.measured?.width ?? FLOW_NODE_WIDTH);
      }), 0)
    : place(["$entry", ...parents.keys()], { x: 0, y: 0 }, id => parents.get(id));
  const aside = nodes.map(node => node.id).filter(id => !positions.has(id) && !sizes.get(id)?.position);
  if (aside.length) {
    const x = right + COLUMN_GAP;
    let y = 0;
    for (const { id } of fixed) {
      const { position, measured } = sizes.get(id)!;
      if (position!.x + (measured?.width ?? FLOW_NODE_WIDTH) > x) {
        y = Math.max(y, position!.y + (measured?.height ?? 100) + ROW_GAP);
      }
    }
    place(aside, { x, y }, (_, index) => aside[index - 1]);
  }
  return positions;
}

// React Flow can report measurements in batches. Freeze the initial positions
// once all cards are measured. Arrange remounts the canvas with a fresh layout.
export function updateLayout(current: CanvasLayout, changes: NodeChange[], graph: Arrangement) {
  const active = new Set(graph.nodes.map(node => node.id));
  let next = current;
  for (const id of current.keys()) {
    if (active.has(id)) continue;
    if (next === current) next = new Map(current);
    next.delete(id);
  }
  for (const change of changes) {
    if (!("id" in change) || !active.has(change.id)) continue;
    if (change.type === "position" && change.position) {
      if (next === current) next = new Map(current);
      next.set(change.id, { ...next.get(change.id), position: change.position });
    }
    if (change.type === "dimensions" && change.dimensions) {
      if (next === current) next = new Map(current);
      next.set(change.id, { ...next.get(change.id), measured: change.dimensions });
    }
  }
  if (next === current) return current;
  if (graph.nodes.every(n => next.get(n.id)?.measured) && graph.nodes.some(n => !next.get(n.id)?.position)) {
    for (const [id, position] of arrangeFlow(graph, next)) {
      const card = next.get(id)!;
      if (!card.position) next.set(id, { ...card, position });
    }
  }
  return next;
}
