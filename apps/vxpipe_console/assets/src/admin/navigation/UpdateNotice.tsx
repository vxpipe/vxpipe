import { ArrowUpRight, CircleArrowUp } from "lucide-react";

export type AvailableUpdate = { version: string };

export function UpdateNotice({ version }: AvailableUpdate) {
  return (
    <a className="navigation-update" href="https://vxpipe.com/en/docs/usage/upgrade" target="_blank" rel="noreferrer">
      <CircleArrowUp size={16} aria-hidden />
      <span>VxPipe {version} is available</span>
      <span>How to update <ArrowUpRight size={13} aria-hidden /></span>
    </a>
  );
}
