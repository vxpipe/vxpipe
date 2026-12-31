import { BaseEdge, BezierEdge, type EdgeProps } from "@xyflow/react";
import { COLUMN_GAP, FLOW_NODE_WIDTH } from "./flow-arrangement";

export function FlowEdge(props: EdgeProps) {
  const { sourceX, sourceY, targetX, targetY, label, labelStyle, labelBgStyle, style, markerEnd } = props;
  if (targetY > sourceY) return <BezierEdge {...props} />;

  // Join the curves in the gap beside the target. The midpoint between
  // non-adjacent siblings may be occupied by another card.
  const pitch = FLOW_NODE_WIDTH + COLUMN_GAP;
  const column = Math.abs(targetX - sourceX) >= pitch ? targetX : sourceX;
  const x = column + (sourceX < targetX ? -pitch : pitch) / 2;
  const turn = 60;
  const path = [
    `M${sourceX},${sourceY}`,
    `C${sourceX},${sourceY + turn} ${x},${sourceY + turn} ${x},${sourceY}`,
    `L${x},${targetY}`,
    `C${x},${targetY - turn} ${targetX},${targetY - turn} ${targetX},${targetY}`,
  ].join(" ");
  // Label the first curve of a sideways transfer so reverse labels stay apart.
  const sideways = sourceY - targetY <= 2 * turn + 10;
  const labelX = sideways ? (sourceX + x) / 2 : x;
  const labelY = sideways ? sourceY + 0.75 * turn : (sourceY + targetY) / 2;
  return <BaseEdge {...{ path, labelX, labelY, label, labelStyle, labelBgStyle, style, markerEnd }} />;
}
