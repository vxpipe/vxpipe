import { useEffect } from "react";
import { useNodesInitialized, useReactFlow, useStore } from "@xyflow/react";

import { flowFitViewOptions } from "./flow-layout";

/** Fit measured cards on open, after additions and when the inspector resizes the canvas. */
export function FitCanvasOnResize() {
  const { fitView } = useReactFlow();
  const initialized = useNodesInitialized();
  const width = useStore((state) => state.width);
  const height = useStore((state) => state.height);
  useEffect(() => {
    if (initialized && width > 0 && height > 0) void fitView(flowFitViewOptions);
  }, [fitView, initialized, width, height]);
  return null;
}
