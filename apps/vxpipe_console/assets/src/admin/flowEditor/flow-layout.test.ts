import { expect, test } from "vitest";
import { transferPath } from "./flow-edge-routes";
import { type CanvasLayout, updateLayout } from "./flow-arrangement";
import { editorFixture } from "./editorFixtures";
import { canvasGraph, canConnectParticipants, positionCanvas } from "./flow-layout";

test("canvas derives participant cards and locked entry edge without changing the source", () => {
  const before = JSON.stringify(editorFixture);
  const graph = canvasGraph(editorFixture, "intake", { intake: 2 });
  expect(graph.nodes.map((node) => node.id)).toEqual(["$entry", "intake", "specialist"]);
  expect(graph.nodes.find((node) => node.id === "intake")?.data).toMatchObject({ label: "intake", issueCount: 2, toolCount: 2, variableCount: 1 });
  expect(graph.nodes.find((node) => node.id === "intake")?.selected).toBe(true);
  expect(graph.edges.find((edge) => edge.id === "$entry-edge")).toMatchObject({ deletable: false, reconnectable: false });
  expect(graph.nodes.every((node) => node.deletable === false)).toBe(true);
  expect(JSON.stringify(editorFixture)).toBe(before);
});

test("drawing permits agent transfers to existing other participants only", () => {
  expect(canConnectParticipants(editorFixture, "intake", "specialist")).toBe(true);
  expect(canConnectParticipants(editorFixture, "intake", "$entry")).toBe(false);
  for (const [source, target] of [["$entry", "intake"], ["specialist", "intake"], ["intake", "intake"], ["intake", "missing"]]) {
    expect(canConnectParticipants(editorFixture, source!, target!)).toBe(false);
  }
  expect(canConnectParticipants({ ...editorFixture, readOnly: true }, "intake", "specialist")).toBe(false);
});

test("transfer drawing rejects humans without transfer admission and accepts implicit phone transfer admission", () => {
  const document = structuredClone(editorFixture);
  document.source.participants.visitor = { type: "human", connection: { service: "web", mode: "receive", admission: "start_call" } };
  expect(canConnectParticipants(document, "intake", "visitor")).toBe(false);
  expect(canConnectParticipants(document, "intake", "caller")).toBe(false);
  document.source.participants.visitor.connection = { service: "phone", mode: "dial", number: "+15550001000" };
  expect(canConnectParticipants(document, "intake", "visitor")).toBe(true);
});

test("agent cards count declared writable variables instead of permission sections", () => {
  const document = structuredClone(editorFixture);
  document.source.call_variables = { sections: {
    contact: { schema: { type: "object", properties: { name: { type: "string" }, address: { type: "object", properties: { city: { type: "string" } } } } } },
    appointment: { schema: { type: "object", properties: { date: { type: "string" }, time: { type: "string" }, reason: { type: "string" } } } },
    routing: { schema: { type: "object", properties: { phone: { type: "string" } } } },
    empty: { schema: { type: "object" } },
  } };
  const agent = document.source.participants.intake;
  if (agent.type !== "agent") throw new Error("Expected agent fixture");
  agent.description = "Long agent description";
  agent.variable_permissions = { contact: ["read", "write"], appointment: ["write", "read"], routing: ["read"], missing: ["read", "write"], empty: ["read", "write"] };
  const before = structuredClone(document);
  const card = canvasGraph(document).nodes.find((node) => node.id === "intake")!;
  expect(card.data).toMatchObject({ label: "intake", subtitle: "", variableCount: 5 });
  expect(document).toEqual(before);
});

test("agent cards omit the prompt fallback and do not count read-only variables", () => {
  const document = structuredClone(editorFixture);
  const agent = document.source.participants.intake;
  if (agent.type !== "agent") throw new Error("Expected agent fixture");
  agent.variable_permissions = { appointment: ["read"] };
  const graph = canvasGraph(document);
  expect(graph.nodes.find((node) => node.id === "intake")?.data).toMatchObject({ subtitle: "", variableCount: 0 });
});

test("human cards show only their name whether or not a saved description exists", () => {
  const document = structuredClone(editorFixture);
  for (const description of ["Appointment specialist", undefined]) {
    document.source.participants.specialist!.description = description;
    const graph = canvasGraph(document);
    expect(graph.nodes.find((node) => node.id === "specialist")?.data).toMatchObject({ label: "specialist", subtitle: "" });
    expect(graph.nodes.find((node) => node.id === "$entry")?.data.subtitle).toBe("Incoming · caller");
  }
});

test("canvas labels follow current names while graph identity stays on refs", () => {
  const document = structuredClone(editorFixture);
  document.source.participants.specialist!.name = "Billing desk";
  document.source.participants.caller!.name = "Front desk";
  const graph = canvasGraph(document, "specialist");
  expect(graph.nodes.find((node) => node.id === "specialist")?.data).toMatchObject({ label: "Billing desk" });
  expect(graph.nodes.find((node) => node.id === "$entry")?.data.subtitle).toBe("Incoming · Front desk");
  expect(graph.nodes.find((node) => node.id === "specialist")).toMatchObject({ id: "specialist" });
  expect(graph.edges.find((edge) => edge.id === "transfer:intake:specialist")).toMatchObject({ source: "intake", target: "specialist", ariaLabel: "Transfer from intake to Billing desk" });
  expect(graph.edges.find((edge) => edge.id === "$entry-edge")).toMatchObject({ ariaLabel: "Entry to intake" });
});

test("edge accessible names use effective names and stay identifiable when dangling", () => {
  const document = structuredClone(editorFixture);
  document.source.participants.intake!.name = "Reception";
  const graph = canvasGraph(document);
  expect(graph.edges.find((edge) => edge.id === "transfer:intake:specialist")).toMatchObject({ ariaLabel: "Transfer from Reception to specialist" });
  const dangling = structuredClone(editorFixture);
  dangling.source.participants.intake = { type: "agent", prompt: "Help.", transfers: ["constructor"] };
  const danglingGraph = canvasGraph(dangling);
  expect(danglingGraph.edges.find((edge) => edge.id === "transfer:intake:constructor")).toMatchObject({ source: "intake", target: "constructor", ariaLabel: "Transfer from intake to constructor" });
});

test("selection distinguishes incoming and outgoing transfers and hides unrelated ones", () => {
  const document = structuredClone(editorFixture);
  document.source.participants.triage = { type: "agent", prompt: "Route the caller.", transfers: ["intake", "specialist"] };
  const edges = (id: string | null) => canvasGraph(document, id).edges;
  const active = edges("intake");
  const blue = { stroke: "var(--primary)", strokeWidth: 3 };
  expect(active.find(edge => edge.id === "transfer:triage:intake")).toMatchObject({ label: "incoming", style: blue });
  const transfer = "transfer:intake:specialist";
  expect(active.find(edge => edge.id === transfer)).toMatchObject({
    label: "outgoing",
    style: { stroke: "var(--foreground)", strokeDasharray: "0 8", strokeLinecap: "round" },
    labelStyle: { fill: "var(--foreground)" },
    markerEnd: { color: "var(--foreground)" },
  });
  expect(active.find(edge => edge.id === "$entry-edge")).toMatchObject({ style: blue, deletable: false });
  expect(active.find(edge => edge.id === "transfer:triage:specialist")).toBeUndefined();
  const incoming = edges("specialist").find(edge => edge.id === transfer);
  expect(incoming).toMatchObject({
    label: "incoming", style: blue, markerEnd: { color: "var(--primary)" },
  });
  expect(incoming?.style?.strokeDasharray).toBeUndefined();

  const overview = edges(null);
  expect(overview).toHaveLength(4);
  expect(edges("removed-in-json")).toEqual(overview);
  for (const edge of overview) {
    expect(edge).toMatchObject({
      type: "flowEdge", style: { stroke: "var(--muted-foreground)" },
      markerEnd: { type: "arrowclosed", color: "var(--muted-foreground)" },
    });
  }
});

test("arrangement follows transfer branches, with shared destinations at their first level and cycles intact", () => {
  const document = structuredClone(editorFixture);
  const people = document.source.participants;
  people.intake = { type: "agent", prompt: "Route.", transfers: ["sales", "support"] };
  people.sales = { type: "agent", prompt: "Sell.", transfers: ["specialist", "billing", "intake"] };
  people.support = { type: "agent", prompt: "Help.", transfers: ["billing", "returns"] };
  people.returns = { type: "agent", prompt: "Refund.", transfers: ["specialist"] };
  people.billing = { type: "agent", prompt: "Bill." };
  people.unassigned = { type: "agent", prompt: "Wait." };
  const graph = positionCanvas(canvasGraph(document));
  const at = (id: string) => graph.nodes.find(node => node.id === id)!.position;

  expect(at("$entry").y).toBeLessThan(at("intake").y);
  expect(at("intake").y).toBeLessThan(at("sales").y);
  expect(at("sales").y).toBe(at("support").y);
  expect(at("sales").y).toBeLessThan(at("specialist").y);
  expect(at("specialist").y).toBe(at("billing").y);
  expect(at("billing").y).toBe(at("returns").y);
  expect(at("billing").x - at("specialist").x).toBeGreaterThan(320);
  expect(at("sales").x).toBe((at("specialist").x + at("billing").x) / 2);
  expect(at("returns").x).toBe(at("support").x);
  expect(at("support").x).toBeGreaterThan(at("billing").x);
  expect(at("unassigned").x - at("returns").x).toBeGreaterThan(320);
  expect(graph.nodes.filter(node => node.id === "billing")).toHaveLength(1);
  expect(graph.edges.some(edge => edge.id === "transfer:sales:intake")).toBe(true);
  expect(positionCanvas(canvasGraph(document, "returns")).nodes.map(n => n.position)).toEqual(graph.nodes.map(n => n.position));
});

test("the built-in transfer tool counts once only when destinations exist", () => {
  const document = structuredClone(editorFixture);
  const intake = document.source.participants.intake;
  if (intake.type !== "agent") throw new Error("Expected an agent");
  const count = () => canvasGraph(document).nodes.find(node => node.id === "intake")!.data.toolCount;
  intake.transfers = [];
  expect(count()).toBe(1);
  intake.transfers = ["specialist", "billing"];
  expect(count()).toBe(2);
});

test("the Entry card follows staff times and its locked backup edge", () => {
  const doc = structuredClone(editorFixture);
  doc.source.incoming_call = {caller:"caller",handled_by:"desk",phone_handler:{fallback:"second"}};
  doc.source.participants.desk = {type:"human",name:"Librarian",connection:{service:"office",mode:"dial",number:"201",ring_timeout_ms:20000}};
  doc.source.participants.second = {type:"human",name:"Backup librarian",connection:{service:"office",mode:"dial",number:"202",ring_timeout_ms:15000}};
  const graph = positionCanvas(canvasGraph(doc));
  const at = (id: string) => graph.nodes.find(node => node.id === id)!.position;
  expect(at("$entry").x).toBe((at("desk").x + at("second").x) / 2);
  expect(at("desk").y).toBe(at("second").y);
  expect(at("second").x).toBeGreaterThan(at("desk").x);
  expect(graph.nodes[0]?.data.route).toEqual({primary:"Librarian · 20s",fallback:"Backup librarian · 15s"});
  expect(graph.edges.find(e=>e.id==="$entry-backup")).toMatchObject({source:"$entry",target:"second",deletable:false,reconnectable:false,ariaLabel:"If unanswered, call Backup librarian"});
  const focused = positionCanvas(canvasGraph(doc, "intake"));
  expect(focused.edges.find(edge => edge.id === "$entry-edge")).toMatchObject({ label: "First" });
  expect(focused.edges.find(edge => edge.id === "$entry-backup")).toMatchObject({
    label: "If unanswered", style: { strokeDasharray: "6 4" },
  });
  expect(focused.nodes.map(node => node.position)).toEqual(graph.nodes.map(node => node.position));
  expect(new Set(graph.nodes.map(n=>JSON.stringify(n.position))).size).toBe(graph.nodes.length);
  delete doc.source.participants.desk.connection.ring_timeout_ms;
  expect(canvasGraph(doc).nodes[0]?.data.route?.primary).toBe("Librarian · 30s");
});

test("a missing staff connection stays repairable", () => {
  const doc = structuredClone(editorFixture);
  doc.source.incoming_call = {caller:"caller",handled_by:"specialist",phone_handler:{}};
  Reflect.deleteProperty(doc.source.participants.specialist!,"connection");
  expect(canvasGraph(doc).nodes[0]?.data.route?.primary).toBe("specialist");
});

test("malformed route fields cannot prevent repair", () => {
  const doc = structuredClone(editorFixture);
  doc.source.incoming_call = {caller:"caller",handled_by:"specialist",phone_handler:{}};
  const invalid = {toString:null};
  Reflect.set(doc.source.incoming_call.phone_handler!, "fallback", invalid);
  const target = doc.source.participants.specialist!;
  if (target.type === "human") Reflect.set(target.connection,"ring_timeout_ms",invalid);
  expect(canvasGraph(doc).nodes[0]?.data.route?.fallback).toBe("Choose a backup");
  expect(doc.source.incoming_call.phone_handler?.fallback).toBe(invalid);
});

test.each([null, "accounts", "service"])("a side-column transfer clears intervening cards with %s selected", selected => {
  const doc = structuredClone(editorFixture);
  doc.source.participants.accounts = { type: "agent", transfers: ["service"], prompt: "Check invoices." };
  doc.source.participants.bookings = { type: "agent", transfers: ["service"], prompt: "Book a call." };
  doc.source.participants.service = { type: "agent", transfers: ["accounts"], prompt: "Arrange a repair." };
  const { nodes, edges } = positionCanvas(canvasGraph(doc, selected));
  const card = (id: string) => nodes.find(node => node.id === id)!.position;
  expect(card("accounts").x).toBe(card("bookings").x);
  expect(card("accounts").y).toBeLessThan(card("bookings").y);
  expect(card("service").y).toBeGreaterThan(card("bookings").y);
  const forward = edges.find(edge => edge.id === "transfer:accounts:service")!;
  expect(forward.data?.viaX).toBeLessThan(card("bookings").x);
  expect(forward.data?.viaX).toBeGreaterThan(card("intake").x + 320);
  expect(edges.find(edge => edge.id === "transfer:service:accounts")).toBeDefined();
  if (selected !== "accounts") {
    const adjacent = edges.find(edge => edge.id === "transfer:bookings:service")!;
    expect(adjacent.data?.viaX).toBeUndefined();
  }
});

test.each([["d", "e"], ["e", "d"], ["c", "d"], ["e", "e"]] as const)(
  "long transfers from a to %s and b to %s have distinct paths", (outer, inner) => {
    const doc = structuredClone(editorFixture);
    for (const id of ["a", "b", "c", "d", "e"]) {
      const transfers = id === "a" ? [outer] : id === "b" ? [inner] : [];
      doc.source.participants[id] = { type: "agent", prompt: "Reply.", transfers };
    }
    const { nodes, edges } = positionCanvas(canvasGraph(doc));
    const lane = (source: string) => edges.find(e => e.source === source)!.data?.viaX;
    const left = nodes.find(n => n.id === "c")!.position.x;
    expect(lane("a")).not.toEqual(lane("b"));
    for (const source of ["a", "b"]) {
      expect(lane(source)).toBeGreaterThan(left - 80);
      expect(lane(source)).toBeLessThan(left);
    }
  },
);

test("two transfers past the same card leave room for a return from Sales to Intake", () => {
  const doc = structuredClone(editorFixture);
  const links: Record<string, string[]> = { intake: ["sales"], sales: ["intake"], a: ["e"], b: ["d"] };
  for (const id of ["intake", "sales", "a", "b", "c", "d", "e"]) {
    doc.source.participants[id] = { type: "agent", prompt: "Reply.", transfers: links[id] ?? [] };
  }
  const { nodes, edges } = positionCanvas(canvasGraph(doc));
  const lane = (source: string) => edges.find(e => e.source === source)!.data?.viaX;
  const left = nodes.find(n => n.id === "c")!.position.x;
  expect(lane("sales")).toBeGreaterThan(left - 80);
  expect(lane("sales")).toBeLessThan(lane("a") as number);
  expect(lane("a")).toBeLessThan(lane("b") as number);
  expect(lane("b")).toBeLessThan(left);
});

test("unequal card heights cannot put two transfer labels on top of each other", () => {
  const doc = structuredClone(editorFixture);
  const heights = { a: 120, b: 120, c: 120, d: 180, e: 180, f: 120 };
  for (const id of Object.keys(heights)) {
    const transfers = id === "a" ? ["f"] : id === "b" ? ["d"] : [];
    doc.source.participants[id] = { type: "agent", prompt: "Reply.", transfers };
  }
  const sizes = new Map(Object.entries(heights).map(([id, height]) => [id, { measured: { width: 320, height } }]));
  const { nodes, edges } = positionCanvas(canvasGraph(doc), sizes);
  const card = (id: string) => nodes.find(node => node.id === id)!;
  const label = (source: string) => {
    const { data, target } = edges.find(edge => edge.source === source)!;
    const from = card(source);
    const to = card(target);
    // The connectors extend 14px beyond the measured cards.
    return transferPath({ data, sourceX: from.position.x + 160, sourceY: from.position.y + from.measured!.height! + 14,
      targetX: to.position.x + 160, targetY: to.position.y - 14 })!.labelY;
  };
  expect(label("a")).toBe(194);
  expect(label("b")).toBe(434);
});

function transferGeometry(links: Record<string, string[]>, layout?: CanvasLayout, options?: { backup?: string; selected?: string }) {
  const doc = structuredClone(editorFixture);
  if (options?.backup) doc.source.incoming_call!.phone_handler = { fallback: options.backup };
  for (const [id, transfers] of Object.entries(links)) {
    doc.source.participants[id] = { type: "agent", prompt: "Reply.", transfers };
  }
  const { nodes, edges } = positionCanvas(canvasGraph(doc, options?.selected), layout);
  const card = (id: string) => nodes.find(node => node.id === id)!.position;
  const transfers = edges.filter(edge => links[edge.source] || (edge.source === "$entry" && edge.label)).map(({ source, target, data }) => {
    const from = card(source);
    const to = card(target);
    // The handles extend 14px beyond each 320 × 100 card, or 4px at Entry.
    const coords = { sourceX: from.x + 160, sourceY: from.y + (source === "$entry" ? 104 : 114),
      targetX: to.x + 160, targetY: to.y - 14 };
    // A direct Bézier label sits at the midpoint between the handles.
    const { labelX, labelY } = transferPath({ ...coords, data }) ?? {
      labelX: (coords.sourceX + coords.targetX) / 2,
      labelY: (coords.sourceY + coords.targetY) / 2,
    };
    return { source, target, labelX, labelY, viaX: data?.viaX };
  });
  return { transfers, card };
}

// Reserve 48 × 20 for each label, including its background.
function expectSeparateLabels(labels: { labelX: number; labelY: number }[]) {
  for (const [index, { labelX, labelY }] of labels.entries()) {
    for (const other of labels.slice(index + 1)) {
      expect(Math.abs(other.labelX - labelX) >= 48 || Math.abs(other.labelY - labelY) >= 20).toBe(true);
    }
  }
}

test("nested return arrows have separate paths and labels even without a forward transfer", () => {
  const { transfers, card } = transferGeometry({ a: [], b: [], c: [], d: ["b"], e: ["a"] });
  const [inner, outer] = transfers;
  expect(inner!.viaX).toBeGreaterThan(card("c").x + 320);
  expect(outer!.viaX).toBeGreaterThan(inner!.viaX as number);
  expectSeparateLabels(transfers);
});

test.each([{ targets: ["d", "e"] }, { targets: ["d", "e", "f"] }])(
  "two senders sharing $targets keep labels off the middle card", ({ targets }) => {
    const { transfers, card } = transferGeometry({ a: targets, b: targets, c: [], d: [], e: [], f: [] });
    expect(transfers).toHaveLength(2 * targets.length);
    const middle = card("c");
    for (const { labelX, labelY } of transfers) {
      const overlaps = labelX + 24 > middle.x && labelX - 24 < middle.x + 320 &&
        labelY + 10 > middle.y && labelY - 10 < middle.y + 100;
      expect(overlaps).toBe(false);
    }
    expectSeparateLabels(transfers);
    expect(new Set(transfers.map(t => t.viaX)).size).toBe(transfers.length);
  },
);

test("return labels stay clear of both forward branches below their sender", () => {
  const { transfers } = transferGeometry({ intake: ["x"], x: ["b"], b: ["c", "d", "x", "intake"], c: [], d: [] });
  const outgoing = transfers.filter(edge => edge.source === "b");
  expect(outgoing).toHaveLength(4);
  expectSeparateLabels(outgoing);
});

test.each(["sales", "support", "billing"])("a single return from %s stays clear of all three branch labels", sender => {
  const { transfers } = transferGeometry({
    intake: ["sales", "support", "billing"], sales: [], support: [], billing: [], [sender]: ["intake"],
  });
  expect(transfers).toHaveLength(4);
  expectSeparateLabels(transfers);
});

test("a single return keeps its midpoint when both branch labels are clear", () => {
  const { transfers, card } = transferGeometry({ intake: ["sales", "support"], sales: ["intake"], support: [] });
  const returning = transfers.find(edge => edge.source === "sales")!;
  expect(returning.labelY).toBe((card("sales").y + 100 + card("intake").y) / 2);
  expectSeparateLabels(transfers);
});

test("moving a return label leaves room for a sideways transfer in the next gap", () => {
  const { transfers } = transferGeometry({
    intake: ["sales", "support", "billing"], sales: [], support: ["intake"], billing: ["sales"],
  });
  expect(transfers).toHaveLength(5);
  expectSeparateLabels(transfers);
});

function manualLayout(positions: Record<string, [number, number]>): CanvasLayout {
  return new Map(Object.entries(positions).map(([id, [x, y]]) => [id, { position: { x, y } }]));
}

test("a return above Reception leaves room for the transfer just below Lobby", () => {
  const links = {
    lobby: ["help", "intake"], help: [], intake: ["sales", "support", "billing"],
    sales: [], support: ["intake"], billing: ["sales"],
  };
  const layout = manualLayout({
    lobby: [400, 0], help: [800, 0], intake: [400, 220],
    sales: [0, 440], support: [400, 440], billing: [800, 440],
  });
  const { transfers } = transferGeometry(links, layout);
  expect(transfers).toHaveLength(7);
  expectSeparateLabels(transfers);
});

test("a return that moves off a diagonal branch also avoids the straight transfer to Help", () => {
  const links = {
    intake: ["sales", "support", "billing"], sales: [], support: ["help"], billing: ["intake"], help: [],
  };
  const layout = manualLayout({
    $entry: [0, -220], intake: [0, 0], sales: [400, 220],
    support: [800, 220], billing: [1400, 220], help: [800, 440],
  });
  const { transfers } = transferGeometry(links, layout);
  expect(transfers).toHaveLength(5);
  expectSeparateLabels(transfers);
});

test("close rows reserve the bend between overlapping handles after a drag", () => {
  const links = {
    intake: ["sales", "support", "billing"], sales: [], support: ["intake", "help"], billing: [], help: [],
  };
  const layout = manualLayout({
    $entry: [0, -220], intake: [0, 0], sales: [440, 120],
    support: [800, 140], billing: [1200, 140], help: [20, 260],
  });
  const { transfers } = transferGeometry(links, layout);
  expect(transfers).toHaveLength(5);
  expectSeparateLabels(transfers);
});

test("a transfer with touching handles cannot push a return label onto a nearby card", () => {
  const links = {
    intake: ["sales", "support", "billing"], sales: [], support: ["intake"], billing: [],
  };
  const layout = manualLayout({
    $entry: [400, -220], intake: [400, 0], sales: [400, 350],
    support: [400, 220], billing: [800, 128],
  });
  const { transfers, card } = transferGeometry(links, layout);
  const returning = transfers.find(edge => edge.source === "support")!;
  const sales = card("sales");
  expect(returning.labelX + 24 <= sales.x || returning.labelX - 24 >= sales.x + 320 ||
    returning.labelY + 10 <= sales.y || returning.labelY - 10 >= sales.y + 100).toBe(true);
  expectSeparateLabels(transfers);
});

test("a clear label at touching handles stays clear when the other bend is blocked", () => {
  const links = { a: ["b"], b: [], c: ["b", "d"], d: [], e: [] };
  const layout = manualLayout({
    a: [0, 0], b: [400, 128], c: [-150, 340], d: [-150, -120], e: [340, 20],
  });
  const { transfers } = transferGeometry(links, layout);
  const first = transfers.find(edge => edge.source === "a")!;
  expect(first.labelX + 24).toBeLessThanOrEqual(340);
  expectSeparateLabels(transfers);
});

test("a return label leaves the connector above Help visible", () => {
  const links = { intake: ["sales"], sales: ["intake", "help"], help: [] };
  const layout = manualLayout({
    $entry: [400, -220], intake: [400, 0], sales: [0, 220], help: [100, 390],
  });
  const { transfers, card } = transferGeometry(links, layout);
  const returning = transfers.find(edge => edge.target === "intake")!;
  const help = card("help");
  expect(Math.abs(returning.labelX - (help.x + 160)) >= 24 + 14 ||
    Math.abs(returning.labelY - help.y) >= 10 + 14).toBe(true);
  expectSeparateLabels(transfers);
});

test("the return to Reception clears the First label below Entry", () => {
  const links = { intake: ["sales"], sales: ["intake"], help: [], backup: [] };
  const layout = manualLayout({
    $entry: [200, -178], intake: [400, 0], sales: [0, 220], backup: [-200, 0], help: [0, 370],
  });
  const { transfers } = transferGeometry(links, layout, { backup: "backup" });
  expect(transfers).toHaveLength(4);
  expectSeparateLabels(transfers);
});

test("a First label by a return bend keeps the shared path beside Backup", () => {
  const links = { intake: [], backup: [], sales: ["intake", "help"], support: ["intake"], help: [] };
  const layout = manualLayout({
    $entry: [200, -250], intake: [0, 0], backup: [368, 220],
    sales: [0, 220], support: [800, 240], help: [200, 440],
  });
  const { transfers, card } = transferGeometry(links, layout, { backup: "backup" });
  const returning = transfers.find(edge => edge.source === "support")!;
  expect(returning.viaX).toBeLessThan(card("backup").x);
});

test("the return to Reception clears the wider If unanswered label", () => {
  const links = { intake: ["sales"], sales: ["intake"], help: [], backup: [] };
  const layout = manualLayout({
    $entry: [-10, -208], intake: [400, 0], sales: [0, 220], backup: [720, 0], help: [0, 370],
  });
  const { transfers } = transferGeometry(links, layout, { backup: "backup" });
  expectSeparateLabels(transfers);
  const backup = transfers.find(edge => edge.target === "backup")!;
  const returning = transfers.find(edge => edge.source === "sales")!;
  expect(Math.abs(backup.labelX - returning.labelX) >= 38 + 24 ||
    Math.abs(backup.labelY - returning.labelY) >= 20).toBe(true);
});

test("two incoming labels have room for the selected style after dragging", () => {
  const links = { intake: [], sales: ["intake"], support: ["intake"] };
  const layout = manualLayout({
    $entry: [0, -220], intake: [0, 0], sales: [800, 220], support: [48.25, 220],
  });
  const { transfers } = transferGeometry(links, layout, { selected: "intake" });
  expect(transfers).toHaveLength(2);
  const [a, b] = transfers;
  expect(Math.abs(a!.labelX - b!.labelX) >= 50 || Math.abs(a!.labelY - b!.labelY) >= 20).toBe(true);
});

test("a slide between fractional card positions clears the measured boundary", () => {
  const links = { sales: ["intake"], intake: [], above: [], below: [], side: [] };
  const layout = manualLayout({
    $entry: [0, -370], intake: [0, 2.48], sales: [0, 155.6],
    above: [100, -150], below: [100, 290], side: [340, 129.96],
  });
  const { transfers, card } = transferGeometry(links, layout);
  const returning = transfers.find(edge => edge.source === "sales")!;
  expect(returning.labelY + 10).toBeLessThanOrEqual(card("side").y);
});

test("distant diagonal branches leave the bends of nested returns available", () => {
  const links = { a: [], b: [], c: [], d: ["b", "q"], e: ["a", "q"], p: ["a", "b"], q: [] };
  const layout = new Map(Object.keys(links).map((id, row) => {
    const position = id === "p" ? { x: 400, y: -800 } : id === "q" ? { x: 400, y: 1600 } : { x: 0, y: row * 200 };
    return [id, { position, measured: { width: 320, height: 100 } }];
  }));
  const { transfers } = transferGeometry(links, layout);
  const labels = transfers.filter(edge => edge.target !== "q" && edge.source !== "p");
  expect(labels).toHaveLength(2);
  expectSeparateLabels(labels);
});

test.each([false, true])("two returns with occupied bends find clear label positions (extra card %s)", extraCard => {
  const links: Record<string, string[]> = { a: [], b: [], c: [], d: ["b"], e: ["a"] };
  const layout: CanvasLayout = new Map(Object.keys(links).map((id, row) => [id, { position: { x: 0, y: row * 200 } }]));
  // Four direct transfers cover the bends and one covers the common midpoint.
  for (const [i, y] of [759, 141, 959, -59, 450].entries()) {
    links["p" + i] = ["q" + i];
    links["q" + i] = [];
    layout.set("p" + i, { position: { x: -100, y: y - 2050 } });
    layout.set("q" + i, { position: { x: 300, y: y + 1950 } });
  }
  if (extraCard) {
    links.barrier = [];
    layout.set("barrier", { position: { x: 340, y: 400 } });
  }
  const { transfers } = transferGeometry(links, layout);
  expect(transfers).toHaveLength(7);
  expectSeparateLabels(transfers);
  for (const edge of transfers.filter(e => e.target === "a" || e.target === "b")) {
    expect(edge.labelX).toBe(edge.viaX);
    expect(edge.labelY).toBeGreaterThan(200);
    expect(edge.labelY).toBeLessThan(700);
    if (extraCard) expect(edge.labelY <= 390 || edge.labelY >= 510).toBe(true);
  }
});

test("a same-row return respects its assigned receiver bend", () => {
  const edge = { sourceX: 160, sourceY: 114, targetX: 560, targetY: -14 };
  const automatic = transferPath({ ...edge, data: undefined })!;
  const assigned = transferPath({ ...edge, data: { viaX: 360, labelAt: "target" } })!;
  expect(automatic.labelY).toBeGreaterThan(edge.sourceY);
  expect(assigned.labelY).toBeLessThan(edge.targetY);
  expect(assigned.path).toBe(automatic.path);
});

test("restoring a key ignores its late drag after another card moves into the old slot", () => {
  const doc = structuredClone(editorFixture);
  const agent = { type: "agent" as const, prompt: "Help with invoices." };
  doc.source.participants.sales = agent;
  doc.source.participants.support = { ...agent };
  const full = canvasGraph(doc);
  const measured = updateLayout(new Map(), full.nodes.map(({id}) => ({
    type: "dimensions" as const, id, dimensions: { width: 320, height: id === "support" ? 222 : 114 },
  })), full);
  const slot = measured.get("sales")!.position!;
  delete doc.source.participants.sales;
  const withoutSales = canvasGraph(doc);
  const moved = updateLayout(measured, [
    { type: "position", id: "support", position: slot },
    { type: "position", id: "sales", position: slot },
  ], withoutSales);
  const restored = updateLayout(moved, [{ type: "dimensions", id: "sales", dimensions: { width: 320, height: 114 } }], full);
  expect(restored.get("support")?.position).toEqual(slot);
  expect(restored.get("sales")!.position!.y).toBeGreaterThan(slot.y + 222);
});
