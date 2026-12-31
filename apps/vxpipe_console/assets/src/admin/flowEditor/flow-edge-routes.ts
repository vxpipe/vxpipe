import type { Edge, EdgeProps, Node } from "@xyflow/react";
import { COLUMN_GAP, FLOW_NODE_WIDTH } from "./flow-arrangement";

const PITCH = FLOW_NODE_WIDTH + COLUMN_GAP;
// The unselected “transfer” label including its background is just over 44px.
const TRANSFER_LABEL_SPACE = 48;

function returnLane(sourceX: number, targetX: number) {
  const column = Math.abs(targetX - sourceX) >= PITCH ? targetX : sourceX;
  return column + (sourceX < targetX ? -PITCH : PITCH) / 2;
}

type Route = { edge: Edge; start: number; end: number };

// A bend can carry one label. If both are taken, try moving a previous
// label to its other bend before falling back to the middle of the path.
function labelBends(group: Route[]) {
  const owners = { source: new Map<string, Edge>(), target: new Map<string, Edge>() };
  const labels = new Map<Edge, "source" | "target">();

  function place(edge: Edge, seen: Set<Edge>): boolean {
    if (seen.has(edge)) return false;
    seen.add(edge);
    const bends = ["source", "target"] as const;
    const free = bends.find(bend => !owners[bend].has(edge[bend]));
    const bend = free ?? bends.find(bend => place(owners[bend].get(edge[bend])!, seen));
    if (!bend) return false;
    owners[bend].set(edge[bend], edge);
    labels.set(edge, bend);
    return true;
  }

  if (group.length > 1) {
    for (const { edge } of group) place(edge, new Set());
  }
  return labels;
}

// A return from the Entry tree can share the same gap as a forward
// transfer in the side column. Keep their paths and labels selectable.
export function routeTransfers(nodes: Node[], edges: Edge[]): Edge[] {
  const byId = new Map(nodes.map(node => [node.id, node]));
  const gaps = new Map<number, Route[]>();
  for (const edge of edges) {
    const source = byId.get(edge.source);
    const target = byId.get(edge.target);
    if (!source || !target) continue;
    const start = source.position.y + (source.measured?.height ?? 100);
    const end = target.position.y;
    const from = source.position.x + FLOW_NODE_WIDTH / 2;
    const to = target.position.x + FLOW_NODE_WIDTH / 2;
    if (start < end) {
      // Keep direct curves unless the line would cross another card.
      if (from !== to || !nodes.some(({ position, measured }) =>
        position.y > source.position.y && position.y < end &&
        position.x < from && position.x + (measured?.width ?? FLOW_NODE_WIDTH) > from)) continue;
    }
    const center = start < end ? from - PITCH / 2 : returnLane(from, to);
    const group = gaps.get(center) ?? [];
    group.push({ edge, start, end });
    gaps.set(center, group);
  }

  const routes = new Map<Edge, Edge>();
  for (const [center, group] of gaps) {
    if (group.length === 1 && group[0]!.start >= group[0]!.end) continue;
    // Leave returns on the left and keep nested forward transfers in order.
    group.sort((a, b) => Number(a.start < a.end) - Number(b.start < b.end) || a.start - b.start || b.end - a.end);
    const labels = labelBends(group);
    // When there are more arrows than free bends, a label must sit on
    // a vertical segment. Leave room on both sides without reordering paths.
    const width = labels.size < group.length ? COLUMN_GAP - TRANSFER_LABEL_SPACE : COLUMN_GAP;
    group.forEach(({ edge }, index) => {
      const viaX = center + width * ((index + 1) / (group.length + 1) - 0.5);
      const labelAt = labels.get(edge);
      routes.set(edge, { ...edge, data: { ...edge.data, viaX, labelAt } });
    });
  }
  return edges.map(edge => routes.get(edge) ?? edge);
}

// Draw from the actual handles. They extend beyond the card rectangles.
export function transferPath({ sourceX, sourceY, targetX, targetY, data }:
  Pick<EdgeProps, "sourceX" | "sourceY" | "targetX" | "targetY" | "data">) {
  const forward = targetY > sourceY;
  if (forward && typeof data?.viaX !== "number") return;
  const x = typeof data?.viaX === "number" ? data.viaX : returnLane(sourceX, targetX);
  const turn = forward ? Math.min(60, (targetY - sourceY) / 4) : 60;
  const rise = forward ? 2 * turn : 0;
  const path = [
    `M${sourceX},${sourceY}`,
    `C${sourceX},${sourceY + turn} ${x},${sourceY + turn} ${x},${sourceY + rise}`,
    `L${x},${targetY - rise}`,
    `C${x},${targetY - turn} ${targetX},${targetY - turn} ${targetX},${targetY}`,
  ].join(" ");

  // A sideways return already needs its first bend to keep reverse labels apart.
  const sideways = !forward && sourceY - targetY <= 2 * turn + 10;
  const bend = forward ? turn : 0.75 * turn;
  if (data?.labelAt === "target") return { path, labelX: (targetX + x) / 2, labelY: targetY - bend };
  if (data?.labelAt === "source" || sideways) {
    return { path, labelX: (sourceX + x) / 2, labelY: sourceY + bend };
  }
  return { path, labelX: x, labelY: (sourceY + targetY) / 2 };
}
