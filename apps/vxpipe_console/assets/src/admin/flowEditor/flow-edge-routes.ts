import type { Edge, EdgeProps, Node } from "@xyflow/react";
import { COLUMN_GAP, FLOW_NODE_WIDTH } from "./flow-arrangement";

const PITCH = FLOW_NODE_WIDTH + COLUMN_GAP;
// The unselected “transfer” label including its background is just over 44px.
const TRANSFER_LABEL_SPACE = 48;
const LABEL_HEIGHT = 20;
// FlowNode renders 28px handles centred on the top and bottom borders.
const HANDLE_RADIUS = 14;
const MAX_TURN = 60;

function returnLane(sourceX: number, targetX: number) {
  const column = Math.abs(targetX - sourceX) >= PITCH ? targetX : sourceX;
  return column + (sourceX < targetX ? -PITCH : PITCH) / 2;
}

type Route = { edge: Edge; start: number; end: number; from: number; to: number };
type Bend = "source" | "target";
type Label = { labelX: number; labelY: number };

function trackX(center: number, width: number, index: number, count: number) {
  return center + width * ((index + 1) / (count + 1) - 0.5);
}

function overlaps(a: Label, b: Label) {
  return Math.abs(a.labelX - b.labelX) < TRANSFER_LABEL_SPACE && Math.abs(a.labelY - b.labelY) < LABEL_HEIGHT;
}

// A bend can carry one label. If both are taken, try moving a previous
// label to its other bend before falling back to the middle of the path.
function labelBends(group: Route[], center: number, width: number, direct: Label[]) {
  const available = new Map<Edge, Bend[]>();
  const owners = { source: new Map<string, Edge>(), target: new Map<string, Edge>() };
  const labels = new Map<Edge, Bend>();

  function place(edge: Edge, seen: Set<Edge>): boolean {
    if (seen.has(edge)) return false;
    seen.add(edge);
    const bends = available.get(edge)!;
    const free = bends.find(bend => !owners[bend].has(edge[bend]));
    const bend = free ?? bends.find(bend => place(owners[bend].get(edge[bend])!, seen));
    if (!bend) return false;
    owners[bend].set(edge[bend], edge);
    labels.set(edge, bend);
    return true;
  }

  if (group.length > 1) {
    group.forEach(({ edge, start, end, from, to }, index) => {
      const viaX = trackX(center, width, index, group.length);
      const bends = (["source", "target"] as const).filter(labelAt => {
        if (!direct.length) return true;
        const point = transferPath({ sourceX: from, sourceY: start + HANDLE_RADIUS,
          targetX: to, targetY: end - HANDLE_RADIUS, data: { viaX, labelAt } })!;
        return !direct.some(other => overlaps(point, other));
      });
      available.set(edge, bends);
      place(edge, new Set());
    });
  }
  return labels;
}

// If every bend is occupied, slide the label along the straight segment.
// The nearest free centre is either the midpoint or one label height
// away from a neighbour. Never shift a label onto the curved part.
function middleOffset(route: Route, x: number, occupied: Label[]) {
  const middle = (route.start + route.end) / 2;
  const half = (route.end - route.start) / 2 - HANDLE_RADIUS;
  const room = half > 0 ? Math.max(0, half - 2 * MAX_TURN) : -half;
  const nearby = occupied.filter(label => Math.abs(x - label.labelX) < TRANSFER_LABEL_SPACE);
  const candidates = [0, ...nearby.flatMap(({ labelY }) =>
    [labelY - middle - LABEL_HEIGHT, labelY - middle + LABEL_HEIGHT])];
  candidates.sort((a, b) => Math.abs(a) - Math.abs(b));
  const offset = candidates.find(delta => Math.abs(delta) <= room &&
    nearby.every(label => Math.abs(middle + delta - label.labelY) >= LABEL_HEIGHT)) ?? 0;
  occupied.push({ labelX: x, labelY: middle + offset });
  return offset;
}

// A return from the Entry tree can share the same gap as a forward
// transfer in the side column. Keep their paths and labels selectable.
export function routeTransfers(nodes: Node[], edges: Edge[]): Edge[] {
  const byId = new Map(nodes.map(node => [node.id, node]));
  const gaps = new Map<number, Route[]>();
  const direct: Label[] = [];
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
      if (from !== to) {
        // A diagonal label is halfway between its handles. Only block
        // a bend when the labels would actually cover one another.
        if (edge.label) direct.push({ labelX: (from + to) / 2, labelY: (start + end) / 2 });
        continue;
      }
      if (!nodes.some(({ position, measured }) =>
        position.y > source.position.y && position.y < end &&
        position.x < from && position.x + (measured?.width ?? FLOW_NODE_WIDTH) > from)) continue;
    }
    const center = start < end ? from - PITCH / 2 : returnLane(from, to);
    const group = gaps.get(center) ?? [];
    group.push({ edge, start, end, from, to });
    gaps.set(center, group);
  }

  const routes = new Map<Edge, Edge>();
  const occupied = direct.slice();
  for (const [center, group] of gaps) {
    if (group.length === 1 && group[0]!.start >= group[0]!.end) continue;
    // Leave returns on the left and keep nested forward transfers in order.
    group.sort((a, b) => Number(a.start < a.end) - Number(b.start < b.end) || a.start - b.start || b.end - a.end);
    let width = COLUMN_GAP;
    let labels = labelBends(group, center, width, direct);
    // When there are more arrows than free bends, a label must sit on
    // a vertical segment. Leave room on both sides without reordering paths.
    if (group.length > 1 && labels.size < group.length) {
      width -= TRANSFER_LABEL_SPACE;
      if (direct.length) labels = labelBends(group, center, width, direct);
    }
    group.forEach((route, index) => {
      const { edge } = route;
      const viaX = trackX(center, width, index, group.length);
      const labelAt = labels.get(edge);
      const labelOffsetY = group.length > 1 && !labelAt ? middleOffset(route, viaX, occupied) : undefined;
      routes.set(edge, { ...edge, data: { ...edge.data, viaX, labelAt, labelOffsetY } });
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
  const turn = forward ? Math.min(MAX_TURN, (targetY - sourceY) / 4) : MAX_TURN;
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
  if (data?.labelAt === "source" || (sideways && data?.labelOffsetY === undefined)) {
    return { path, labelX: (sourceX + x) / 2, labelY: sourceY + bend };
  }
  const offset = typeof data?.labelOffsetY === "number" ? data.labelOffsetY : 0;
  return { path, labelX: x, labelY: (sourceY + targetY) / 2 + offset };
}
