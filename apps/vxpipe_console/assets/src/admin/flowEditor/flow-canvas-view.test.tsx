import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { FlowCanvas, FlowCanvasView } from "./flow-canvas";
import type { CanvasNode } from "./flow-layout";
import { editorFixture } from "./editorFixtures";

vi.mock("@xyflow/react", async (importOriginal) => ({
  ...await importOriginal<typeof import("@xyflow/react")>(),
  Background: () => null, Controls: () => null,
  ReactFlow: ({ nodes, onNodesChange, onConnect, onPaneClick }: {
    nodes: CanvasNode[];
    onNodesChange: (changes: unknown[]) => void;
    onConnect: (edge: { source: string; target: string }) => void; onPaneClick: () => void;
  }) => <><button onClick={() => onConnect({ source: "agent", target: "desk" })}>Link</button>
    <output>{JSON.stringify(Object.fromEntries(nodes.map(n => [n.id, n.position])))}</output>
    <button onClick={() => onNodesChange(nodes.map(n => ({
      type: "dimensions", id: n.id, dimensions: { width: 320, height: n.id === "$entry" ? 260 : n.id === "specialist" ? 62 : 100 },
    })))}>Measure</button>
    <button onClick={() => onNodesChange([{ type: "position", id: "specialist", position: { x: 900, y: 430 } }])}>Drag</button>
    <button onClick={onPaneClick}>Clear</button></>,
}));
vi.mock("./flow-node", () => ({ FlowNode: () => null }));

afterEach(cleanup);

test("canvas respects projected connection eligibility and clears the active node", () => {
  const onConnect = vi.fn();
  const onSelectNode = vi.fn();
  const props = { graph: { nodes: [], edges: [] }, onNodesChange: vi.fn(), onConnect, onSelectNode, onSelectEdge: vi.fn() };
  const { rerender } = render(<FlowCanvasView {...props} canConnect={() => false} />);
  fireEvent.click(screen.getByText("Link"));
  expect(onConnect).not.toHaveBeenCalled();
  rerender(<FlowCanvasView {...props} canConnect={() => true} />);
  fireEvent.click(screen.getByText("Link"));
  expect(onConnect).toHaveBeenCalledWith("agent", "desk");
  fireEvent.click(screen.getByText("Clear"));
  expect(onSelectNode).toHaveBeenCalledWith(null);
});

test("the initial layout clears tall cards and keeps measured and dragged positions until Arrange", () => {
  const doc = structuredClone(editorFixture);
  doc.source.participants.sales = { type: "agent", prompt: "Sell." };
  const props = { onConnect: vi.fn(), onSelectNode: vi.fn(), onSelectEdge: vi.fn() };
  const view = (key: number) => <FlowCanvas key={key} {...props} document={structuredClone(doc)} selectedNodeId="intake" />;
  const positions = () => JSON.parse(screen.getByRole("status").textContent!);
  const { rerender } = render(view(0));
  fireEvent.click(screen.getByText("Measure"));
  expect(positions().intake.y).toBeGreaterThan(positions().$entry.y + 260);
  fireEvent.click(screen.getByText("Drag"));
  const edited = positions();
  expect(edited.specialist).toEqual({ x: 900, y: 430 });
  doc.source.participants.intake = { type: "agent", prompt: "Help.", transfers: ["sales", "specialist"] };
  rerender(view(0));
  expect(positions()).toEqual(edited);
  rerender(view(1));
  fireEvent.click(screen.getByText("Measure"));
  expect(positions().sales.y).toBe(positions().specialist.y);
  expect(positions().specialist.x).toBeGreaterThan(positions().sales.x);
  expect(positions().specialist).not.toEqual(edited.specialist);
});

test("adding an agent after an unconnected human leaves both cards visible", () => {
  const doc = structuredClone(editorFixture);
  const view = () => <FlowCanvas document={structuredClone(doc)} selectedNodeId={null} onConnect={vi.fn()}
    onSelectNode={vi.fn()} onSelectEdge={vi.fn()} />;
  const measure = () => {
    fireEvent.click(screen.getByText("Measure"));
    return JSON.parse(screen.getByRole("status").textContent!);
  };
  const { rerender } = render(view());
  measure();
  doc.source.participants.desk = { type: "human", connection: { service: "web", mode: "receive", admission: "transfer" } };
  rerender(view());
  const { desk } = measure();
  doc.source.participants.triage = { type: "agent", prompt: "Route callers." };
  rerender(view());
  const next = measure();
  expect(next.desk).toEqual(desk);
  expect(next.triage.y).toBeGreaterThan(desk.y + 100);
});
