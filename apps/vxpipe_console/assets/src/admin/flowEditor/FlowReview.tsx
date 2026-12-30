import { useRef, useState, type ReactNode } from "react";
import { ArrowLeft, ArrowUpRight, CheckCircle2, CircleAlert, ClipboardCheck, RotateCw, TriangleAlert } from "lucide-react";
import { Badge } from "../components/ui/badge";
import { Button } from "../components/ui/button";
import { Skeleton } from "../components/ui/skeleton";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "../components/ui/tabs";
import { ModelPricing, CostSummary, type CostPreview } from "./ReviewCost";
import "./flow-review.css";

export type ReviewFinding = {
  code?: string;
  originalReason?: string;
  title: string;
  detail: string;
  location: string;
  action: string;
  path: string[];
};

export type ReviewProps = {
  flowName: string;
  revision: string;
  initialTab: "all" | "cost";
  initialOpen: boolean;
  status: "loading" | "unavailable" | "ready";
  onRetry: () => void;
  errors: ReviewFinding[];
  warnings: ReviewFinding[];
  summary: string;
  cost: CostPreview;
  onShow: (path: string[]) => void;
  renderEditor: (actions: ReactNode, openErrors: () => void) => ReactNode;
  renderFeedback?: (openErrors: () => void, show: (path: string[]) => void) => ReactNode;
  onRecheck?: () => void;
  onServices?: () => void;
  actions?: ReactNode;
  reviewActions?: ReactNode;
};

function Findings({ errors, warnings, onShow, onRecheck, onServices }: Pick<ReviewProps, "errors" | "warnings" | "onShow" | "onRecheck" | "onServices">) {
  if (!errors.length && !warnings.length) return <div className="review-clear">
    <CheckCircle2 aria-hidden />No findings in this view
  </div>;
  return <ul className="review-findings">
    {[...errors, ...warnings].map((item, index) => {
      const error = index < errors.length;
      const Icon = error ? CircleAlert : TriangleAlert;
      const services = ["provider_credential_unavailable", "provider_service_forbidden", "telephony_caller_id_missing"].includes(item.code ?? "");
      const retry = services || item.code === "caller_id_not_in_inventory" || item.code === "phone_entry_loop";
      return <li key={JSON.stringify([item.code, item.path, item.title, item.originalReason ?? item.detail])}>
        <Icon className={error ? "review-error" : "review-warning"} aria-hidden />
        <div>
          <h3><span className="sr-only">{error ? "Error. " : "Warning. "}</span>{item.title}</h3>
          <p>{item.detail}</p>
          {item.location && <div className="review-location">{item.location}</div>}
          {services && onServices && <Button variant="link" size="sm" onClick={onServices}>Open services</Button>}
          {retry && onRecheck && <Button variant="link" size="sm" onClick={onRecheck}>Save to recheck</Button>}
        </div>
        <Button size="sm" variant="ghost" data-finding={JSON.stringify([item.code, item.path, item.originalReason ?? item.detail])} aria-label={item.action} onClick={() => onShow(item.path)}>
          {item.action === "Show source" ? "Show source" : "Show"} <ArrowUpRight aria-hidden />
        </Button>
      </li>;
    })}
  </ul>;
}

function EditorPane({ open, launcher, openErrors, show, renderEditor, renderFeedback }:
  Pick<ReviewProps, "renderEditor" | "renderFeedback"> & {
    open: boolean; launcher: ReactNode; openErrors: () => void; show: (path: string[]) => void;
  }) {
  return <>
    <div inert={open} aria-hidden={open} className="review-editor">
      {renderEditor(launcher, openErrors)}
    </div>
    {renderFeedback?.(openErrors, show)}
  </>;
}

export function FlowReview({ flowName, revision, errors, warnings, initialTab, initialOpen, status, onRetry,
  onShow, cost, summary, actions, reviewActions, renderEditor, renderFeedback, onRecheck, onServices }: ReviewProps) {
  const [open, setOpen] = useState(initialOpen);
  const [tab, setTab] = useState<string>(initialTab);
  const opener = useRef<HTMLButtonElement>(null);
  const returnFocus = useRef<HTMLElement | null>(null);
  const back = useRef<HTMLButtonElement>(null);
  const lastAction = useRef<string | undefined>(undefined);
  const lastScroll = useRef(0);
  const scroll = useRef<HTMLDivElement>(null);
  const costTab = useRef<HTMLButtonElement>(null);
  function openReview(filter?: "errors" | "warnings", trigger?: HTMLElement) {
    if (filter) changeTab(filter);
    returnFocus.current = trigger ?? opener.current;
    setOpen(true);
    requestAnimationFrame(() => {
      const list = scroll.current;
      if (!list) return;
      list.scrollTop = filter ? 0 : lastScroll.current;
      const last = !filter && lastAction.current
        ? Array.from(list.querySelectorAll<HTMLElement>("[data-finding]")).find(el => el.dataset.finding === lastAction.current)
        : undefined;
      (last ?? back.current)?.focus({ preventScroll: true });
    });
  }
  function returnToEditor(path?: string[]) {
    lastScroll.current = scroll.current?.scrollTop ?? 0;
    lastAction.current = path && document.activeElement instanceof HTMLElement ? document.activeElement.dataset.finding : undefined;
    setOpen(false);
    if (path) onShow(path);
    else requestAnimationFrame(() => {
      (returnFocus.current?.isConnected ? returnFocus.current : opener.current)?.focus();
    });
  }
  function changeTab(next: string) {
    setTab(next);
    if (scroll.current) scroll.current.scrollTop = 0;
  }
  const launcher = <nav aria-label="Flow tools" className="review-nav">
    <div className="review-entry">
      <Button ref={opener} variant="ghost" className="review-launch" onClick={() => openReview()}>
        <ClipboardCheck aria-hidden />Review
      </Button>
      {!!errors.length && <Button className="review-shortcut review-error" variant="ghost"
        aria-label={errors.length + (errors.length === 1 ? " issue" : " issues")} title="Review errors"
        onClick={e => openReview("errors", e.currentTarget)}><CircleAlert aria-hidden />{errors.length}</Button>}
      {!!warnings.length && <Button className="review-shortcut review-warning" variant="ghost"
        aria-label={warnings.length + (warnings.length === 1 ? " warning" : " warnings")} title="Review warnings"
        onClick={e => openReview("warnings", e.currentTarget)}><TriangleAlert aria-hidden />{warnings.length}</Button>}
    </div>
    {!open && actions}
  </nav>;
  const filters = [
    { id: "all", text: "All", count: errors.length + warnings.length },
    { id: "errors", text: "Errors", count: errors.length },
    { id: "warnings", text: "Warnings", count: warnings.length },
  ];
  return <>
    <EditorPane open={open} launcher={launcher} renderEditor={renderEditor} renderFeedback={renderFeedback}
      openErrors={() => openReview("errors")} show={returnToEditor} />
    <section className="flow-review" aria-label="Flow review" hidden={!open}>
      {open && <header className="review-header">
        <Button variant="ghost" ref={back} onClick={() => returnToEditor()}><ArrowLeft aria-hidden />Editor</Button>
        <strong title={flowName}>{flowName}</strong>
        <Badge variant="secondary">{revision}</Badge>
        {reviewActions ?? actions}
      </header>}
      <div className="review-scroll" ref={scroll}>
        {open && <>
        <div className="review-body">
          <div className="review-heading"><h1>Flow review</h1>
            <Badge className="review-mobile-state" variant="secondary">{revision}</Badge>
          </div>
          {status === "loading" ? <div role="status" aria-busy="true">
            <p>Checking for additional warnings…</p>
            <Skeleton className="mt-2 h-2 w-40 motion-reduce:animate-none" />
          </div> : status === "unavailable" ? <div className="review-retry" role="alert">
            <p>Couldn’t check for additional warnings. Existing findings are still available.</p>
            <Button size="sm" variant="outline" onClick={onRetry}><RotateCw aria-hidden />Try again</Button>
          </div> : <p role="status">{summary}</p>}
            <Tabs value={tab} onValueChange={changeTab} className="review-tabs">
              <TabsList variant="line" aria-label="Review sections">
                {filters.map(({ id, text, count }) => <TabsTrigger key={id} value={id}>
                  {text} <span className={"review-count " + (count ? "count-" + id : "")}>{count}</span>
                </TabsTrigger>)}
                <TabsTrigger ref={costTab} value="cost">Cost Preview</TabsTrigger>
              </TabsList>
              {tab === "cost" ? <TabsContent value="cost"><ModelPricing cost={cost} /></TabsContent> :
                <div className="review-columns">
                  <div>
                    {filters.map(({ id }) => <TabsContent key={id} value={id}>
                      <Findings errors={id === "warnings" ? [] : errors}
                        warnings={id === "errors" ? [] : warnings} onShow={returnToEditor} onRecheck={onRecheck} onServices={onServices} />
                    </TabsContent>)}
                  </div>
                  <aside aria-label="Call summary">
                    <CostSummary cost={cost} onAnalyze={() => { changeTab("cost"); costTab.current?.focus(); }} />
                  </aside>
                </div>}
            </Tabs>
        </div>
        </>}
      </div>
    </section>
  </>;
}
