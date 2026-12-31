import { BaseEdge, BezierEdge, type EdgeProps } from "@xyflow/react";
import { transferPath } from "./flow-edge-routes";

export function FlowEdge(props: EdgeProps) {
  const curve = transferPath(props);
  if (!curve) return <BezierEdge {...props} />;
  const { label, labelStyle, labelBgStyle, style, markerEnd } = props;
  return <BaseEdge {...curve} {...{ label, labelStyle, labelBgStyle, style, markerEnd }} />;
}
