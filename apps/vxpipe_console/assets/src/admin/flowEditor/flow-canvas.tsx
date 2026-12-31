import { useEffect, useMemo, useState } from "react";
import { Background, Controls, ReactFlow, type OnNodesChange } from "@xyflow/react";
import { updateLayout, type CanvasLayout } from "./flow-arrangement";
import { FitCanvasOnResize } from "./fit-canvas-on-resize";
import { FlowEdge } from "./flow-edge";
import { FlowNode } from "./flow-node";
import { canvasGraph, canConnectParticipants, flowFitViewOptions, positionCanvas } from "./flow-layout";
import type { SourceDocument } from "./types";

const nodeTypes = { flowNode: FlowNode };
const edgeTypes = { flowEdge: FlowEdge };
export type FlowCanvasProps = {
  document: SourceDocument;
  selectedNodeId: string | null;
  issues?: Record<string, number>;
  onConnect: (source: string, target: string) => void;
  onSelectNode: (id: string | null) => void;
  onSelectEdge: (id: string) => void;
};

export function FlowCanvas({ document, selectedNodeId, issues, onConnect, onSelectNode, onSelectEdge }: FlowCanvasProps) {
  const [positions, setPositions] = useState<CanvasLayout>(() => new Map());
  const projection = useMemo(() => canvasGraph(document, selectedNodeId, issues), [document, selectedNodeId, issues]);
  // Removing a participant need not cause a measurement or drag event.
  useEffect(() => {
    setPositions(current => updateLayout(current, [], projection));
  }, [projection]);
  const graph = useMemo(() => positionCanvas(projection, positions), [projection, positions]);
  return <FlowCanvasView {...{ graph, onConnect, onSelectNode, onSelectEdge }}
    onNodesChange={changes => setPositions(current => updateLayout(current, changes, projection))}
    canConnect={(source, target) => canConnectParticipants(document, source, target)} />;
}

export function FlowCanvasView({ graph, onNodesChange, canConnect, onConnect, onSelectNode, onSelectEdge }:
  Pick<FlowCanvasProps, "onConnect" | "onSelectNode" | "onSelectEdge"> & {
    graph: ReturnType<typeof positionCanvas>;
    onNodesChange: OnNodesChange;
    canConnect: (source: string, target: string) => boolean;
  }) {
  return (
    <div data-flow-editor-canvas className="absolute inset-y-0 left-0 right-0 lg:right-[34rem]">
      <ReactFlow
        nodes={graph.nodes}
        edges={graph.edges}
        nodeTypes={nodeTypes}
        edgeTypes={edgeTypes}
        onNodesChange={onNodesChange}
        isValidConnection={({ source, target }) => canConnect(source, target)}
        onConnect={({ source, target }) => { if (canConnect(source, target)) onConnect(source, target); }}
        onNodeClick={(_, node) => onSelectNode(node.id)}
        onEdgeClick={(_, edge) => onSelectEdge(edge.id)}
        onPaneClick={() => onSelectNode(null)}
        deleteKeyCode={null}
        fitView
        minZoom={flowFitViewOptions.minZoom}
        fitViewOptions={flowFitViewOptions}
      >
        <FitCanvasOnResize />
        <Background color="var(--border)" gap={20} />
        <Controls showInteractive={false} className="bottom-40 lg:bottom-0" />
      </ReactFlow>
    </div>
  );
}
