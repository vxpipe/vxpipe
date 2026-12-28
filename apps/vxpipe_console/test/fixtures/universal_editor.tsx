import { VoiceCatalogContext, type VoiceCatalogClient } from "../../assets/src/admin/voiceCatalog";
import React from "react";
import { createRoot } from "react-dom/client";
import { FlowEditor } from "../../assets/src/admin/flowEditor/flow-editor";
import { EditorTheme } from "../../assets/src/admin/flowEditor/EditorTheme";
import { createEditorApi } from "../../assets/src/admin/flowEditor/editor-api";
import { parseSource } from "../../assets/src/admin/flowEditor/source";

const bootstrap = await fetch("/__editor/bootstrap").then(response => response.json());
const api = createEditorApi(bootstrap.tenant, "local-browser-acceptance", fetch);
let savedId = new URLSearchParams(location.search).get("id") ?? undefined;
const snapshot = savedId ? await api.read(savedId, new AbortController().signal)
  : { document: parseSource(JSON.stringify(bootstrap.source)) };
const office = { id: "11111111111111111111111111111111", name: "Office voice", attributes: [] };
const voices: VoiceCatalogClient = {
  describe: async scope => ({ providerName: "Fish Audio", modelName: scope.model, search: false, filters: [] }),
  list: async () => ({ voices: [office], nextCursor: null }),
  get: async (_scope, id) => id === office.id ? office : { id, name: "Default voice", attributes: [] },
};
createRoot(document.getElementById("root")!).render(
  <EditorTheme theme={bootstrap.theme}><VoiceCatalogContext value={voices}><FlowEditor
    snapshot={snapshot}
    catalog={bootstrap.catalog} lookups={bootstrap.lookups}
    execute={api.execute} backHref="/" servicesHref="/"
    onNavigate={() => {}}
    onSaved={saved => { savedId = saved.flowId; Object.assign(window, { universalEditorSaved: saved }); }}
    onReload={signal => api.read(savedId!, signal)}
  /></VoiceCatalogContext></EditorTheme>,
);
