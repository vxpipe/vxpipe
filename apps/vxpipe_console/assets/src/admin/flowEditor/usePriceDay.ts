import { useSyncExternalStore } from "react";

const dayMs = 86_400_000;
const utcDay = () => new Date().toISOString().slice(0, 10);
const inactive = () => () => {};

// Check the cached rates at midnight and on tab resume. A visible tab can
// also sleep through midnight with its timer paused and no visibility event.
function watchDay(changed: () => void) {
  let timer: number;
  function schedule() {
    const untilMidnight = dayMs - Date.now() % dayMs;
    timer = window.setTimeout(refresh, Math.min(untilMidnight, 60_000));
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
