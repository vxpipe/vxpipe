import type { Edge, EdgeProps, Node } from "@xyflow/react";
import { COLUMN_GAP, FLOW_NODE_WIDTH } from "./flow-arrangement";

const PITCH = FLOW_NODE_WIDTH + COLUMN_GAP;
// The unselected “transfer” label including its background is just over 44px.
const TRANSFER_LABEL_SPACE = 48;
const LABEL_HEIGHT = 20;
// FlowNode renders 28px participant handles and an 8px output on Entry.
const HANDLE_RADIUS = 14;
const ENTRY_RADIUS = 4;
const MAX_TURN = 60;

function returnLane(sourceX: number, targetX: number) {
  const column = Math.abs(targetX - sourceX) >= PITCH ? targetX : sourceX;
  return column + (sourceX < targetX ? -PITCH : PITCH) / 2;
}

type Route = { edge: Edge; start: number; end: number; from: number; to: number; outputRadius: number };
type Bend = "source" | "target";
type Label = { labelX: number; labelY: number };
type Bounds = { left: number; right: number; top: number; bottom: number; center?: Label & { halfWidth: number } };

function trackX(center: number, width: number, index: number, count: number) {
  return center + width * ((index + 1) / (count + 1) - 0.5);
}

// These two backgrounds are wider than the overview label. Account for
// them after assigning lanes so selecting an agent keeps the same paths.
function labelWidth(edge: Edge) {
  if (edge.id === "$entry-backup") return 76;
  return edge.label === "incoming" ? 50 : TRANSFER_LABEL_SPACE;
}

function labelBounds({ labelX, labelY }: Label, width = TRANSFER_LABEL_SPACE): Bounds {
  const halfWidth = width / 2;
  return {
    center: { labelX, labelY, halfWidth },
    left: labelX - halfWidth, right: labelX + halfWidth,
    top: labelY - LABEL_HEIGHT / 2, bottom: labelY + LABEL_HEIGHT / 2,
  };
}

function overlaps(a: Bounds, b: Bounds) {
  // Compare label centres directly. Rounding each edge separately can
  // hide a collision at fractional drag coordinates.
  if (a.center && b.center) {
    return Math.abs(a.center.labelX - b.center.labelX) < a.center.halfWidth + b.center.halfWidth &&
      Math.abs(a.center.labelY - b.center.labelY) < LABEL_HEIGHT;
  }
  return a.left < b.right && a.right > b.left && a.top < b.bottom && a.bottom > b.top;
}

function handles({ start, end, from, to, outputRadius }: Route) {
  return { sourceX: from, sourceY: start + outputRadius, targetX: to, targetY: end - HANDLE_RADIUS };
}

function midpoint(route: Route): Label {
  const { sourceX, sourceY, targetX, targetY } = handles(route);
  return { labelX: (sourceX + targetX) / 2, labelY: (sourceY + targetY) / 2 };
}

function freeBends(route: Route, viaX: number, occupied: Bounds[], width = TRANSFER_LABEL_SPACE) {
  return (["source", "target"] as const).filter(labelAt => {
    if (!occupied.length) return true;
    const box = labelBounds(transferPath({ ...handles(route), data: { viaX, labelAt } })!, width);
    return !occupied.some(other => overlaps(box, other));
  });
}

// A bend can carry one label. If both are taken, try moving a previous
// label to its other bend before falling back to the middle of the path.
function labelBends(group: Route[], center: number, width: number, direct: Bounds[]) {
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
    group.forEach((route, index) => {
      const { edge } = route;
      const viaX = trackX(center, width, index, group.length);
      available.set(edge, freeBends(route, viaX, direct));
      place(edge, new Set());
    });
  }
  return labels;
}

// If every bend is occupied, slide the label along the straight segment.
// Start at the midpoint and try the nearest boundaries of cards and labels.
function middleOffset(route: Route, x: number, occupied: Bounds[], width = TRANSFER_LABEL_SPACE) {
  const { sourceY, targetY } = handles(route);
  const middle = (sourceY + targetY) / 2;
  const half = (targetY - sourceY) / 2;
  const room = half > 0 ? Math.max(0, half - 2 * MAX_TURN) : -half;
  const { left, right } = labelBounds({ labelX: x, labelY: middle }, width);
  const nearby = occupied.filter(box => left < box.right && right > box.left);
  const candidates = [0, ...nearby.flatMap(({ top, bottom }) =>
    [top - LABEL_HEIGHT / 2 - middle, bottom + LABEL_HEIGHT / 2 - middle])];
  candidates.sort((a, b) => Math.abs(a) - Math.abs(b));
  return candidates.find(delta => Math.abs(delta) <= room &&
    !nearby.some(box => overlaps(labelBounds({ labelX: x, labelY: middle + delta }, width), box)));
}

// The input arrowhead and the connectors extend past the card rectangle.
function nodeBounds({ position: { x, y }, measured, data }: Node): Bounds[] {
  const width = measured?.width ?? FLOW_NODE_WIDTH;
  const bottom = y + (measured?.height ?? 100);
  const center = x + width / 2;
  const boxes = [{ left: x, right: x + width, top: y, bottom }];
  if (data.kind !== "entry") {
    boxes.push({ left: center - HANDLE_RADIUS, right: center + HANDLE_RADIUS, top: y - 2 * HANDLE_RADIUS, bottom: y });
  }
  if (data.kind !== "human") {
    const radius = data.kind === "entry" ? ENTRY_RADIUS : HANDLE_RADIUS;
    boxes.push({ left: center - radius, right: center + radius, top: bottom, bottom: bottom + radius });
  }
  return boxes;
}

// Keep the existing paths. Only move a label when its rendered position
// overlaps a card or another label, and only to a completely clear spot.
function separateLabels(nodes: Node[], labelled: Route[], routes: Map<Edge, Edge>) {
  const occupied = nodes.flatMap(nodeBounds);
  const movable = new Map<Route, number>();
  for (const route of labelled) {
    const { edge } = route;
    const data = (routes.get(edge) ?? edge).data;
    const curve = transferPath({ ...handles(route), data });
    if (curve) movable.set(route, occupied.length);
    occupied.push(labelBounds(curve ?? midpoint(route), labelWidth(edge)));
  }

  for (const [route, index] of movable) {
    const current = occupied[index]!;
    if (!occupied.some(box => box !== current && overlaps(box, current))) continue;
    const edge = routes.get(route.edge) ?? route.edge;
    const others = occupied.filter(box => box !== current);
    const viaX = typeof edge.data?.viaX === "number" ? edge.data.viaX : returnLane(route.from, route.to);
    const width = labelWidth(edge);
    const [labelAt] = freeBends(route, viaX, others, width);
    const labelOffsetY = labelAt ? undefined : middleOffset(route, viaX, others, width);
    if (!labelAt && labelOffsetY === undefined) continue;
    const data = { ...edge.data, labelAt, labelOffsetY };
    occupied[index] = labelBounds(transferPath({ ...handles(route), data })!, width);
    routes.set(route.edge, { ...edge, data });
  }
}

// A return from the Entry tree can share the same gap as a forward
// transfer in the side column. Keep their paths and labels selectable.
export function routeTransfers(nodes: Node[], edges: Edge[]): Edge[] {
  const byId = new Map(nodes.map(node => [node.id, node]));
  const gaps = new Map<number, Route[]>();
  const direct: Bounds[] = [];
  const labelled: Route[] = [];
  for (const edge of edges) {
    const source = byId.get(edge.source);
    const target = byId.get(edge.target);
    if (!source || !target) continue;
    const start = source.position.y + (source.measured?.height ?? 100);
    const end = target.position.y;
    const from = source.position.x + FLOW_NODE_WIDTH / 2;
    const to = target.position.x + FLOW_NODE_WIDTH / 2;
    // Lane widths depend on the original bend assignments. Use the actual
    // Entry connector only when checking labels on the finished paths.
    const route = { edge, start, end, from, to, outputRadius: HANDLE_RADIUS };
    if (edge.label) labelled.push(source.data.kind === "entry" ? { ...route, outputRadius: ENTRY_RADIUS } : route);
    if (start < end) {
      // Keep direct curves unless the line would cross another card.
      if (from !== to) {
        // Reserve the diagonal midpoint between card borders for lane assignment.
        if (edge.label) direct.push(labelBounds({ labelX: (from + to) / 2, labelY: (start + end) / 2 }));
        continue;
      }
      if (!nodes.some(({ position, measured }) =>
        position.y > source.position.y && position.y < end &&
        position.x < from && position.x + (measured?.width ?? FLOW_NODE_WIDTH) > from)) continue;
    }
    const center = start < end ? from - PITCH / 2 : returnLane(from, to);
    const group = gaps.get(center) ?? [];
    group.push(route);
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
      const labelOffsetY = group.length > 1 && !labelAt ? middleOffset(route, viaX, occupied) ?? 0 : undefined;
      if (labelOffsetY !== undefined) {
        occupied.push(labelBounds({ labelX: viaX, labelY: midpoint(route).labelY + labelOffsetY }));
      }
      routes.set(edge, { ...edge, data: { ...edge.data, viaX, labelAt, labelOffsetY } });
    });
  }
  separateLabels(nodes, labelled, routes);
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
