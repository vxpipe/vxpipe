import { useSyncExternalStore } from "react";

const dayMs = 86_400_000;
const utcDay = () => new Date().toISOString().slice(0, 10);
const inactive = () => () => {};

// Date changes use the rates already in the editor lookup. A background tab
// can miss the midnight timer, so check the day again when it resumes.
function watchDay(changed: () => void) {
  let timer: number;
  function schedule() {
    timer = window.setTimeout(refresh, dayMs - Date.now() % dayMs);
  }
  function refresh() {
    window.clearTimeout(timer);
    schedule();
    changed();
  }
  schedule();
  document.addEventListener("visibilitychange", refresh);
  return () => {
    window.clearTimeout(timer);
    document.removeEventListener("visibilitychange", refresh);
  };
}

export function usePriceDay(enabled: boolean) {
  return useSyncExternalStore(enabled ? watchDay : inactive, utcDay);
}
