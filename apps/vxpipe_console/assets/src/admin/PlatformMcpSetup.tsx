import { Tabs, TabsContent, TabsList, TabsTrigger } from "./components/ui/tabs";
import { CopyButton } from "./CopyButton";

export function PlatformMcpSetup({ endpoint, className = "p-4 sm:p-6" }: { endpoint: string; className?: string }) {
  const argument = /^[a-zA-Z0-9._:/-]+$/.test(endpoint)
    ? endpoint
    : "'" + endpoint.replaceAll("'", "'\\''") + "'";
  const clients = [
    {
      id: "codex",
      name: "Codex",
      setup: "In your terminal, run this command to add VxPipe to Codex.",
      value: `codex mcp add vxpipe --url ${argument}`,
      login: "If Codex doesn’t open a sign-in page, run this command.",
      command: "codex mcp login vxpipe",
    },
    {
      id: "claude",
      name: "Claude Code",
      setup: "In your project folder, run this command to add VxPipe to Claude Code.",
      value: `claude mcp add --transport http vxpipe ${argument}`,
      login: <>Open Claude Code in the same folder. Type <code>/mcp</code> and select <strong>vxpipe</strong> to start signing in.</>,
    },
    {
      id: "opencode",
      name: "OpenCode CLI",
      setup: "In your project folder, run this command to add VxPipe to OpenCode.",
      value: `opencode mcp add vxpipe --url ${argument}`,
      login: "Run this command to open the sign-in page in your browser.",
      command: "opencode mcp auth vxpipe",
    },
    {
      id: "others",
      name: "Others",
      setup: "In your agent’s settings, add a remote MCP server and paste this URL.",
      value: endpoint,
      login: "Save the server, then connect to it from your agent to sign in.",
    },
  ];
  return (
    <section aria-label="Platform MCP setup" className={className}>
      <div className="max-w-[74ch] space-y-4 text-sm leading-6">
        <p>With your permission, your coding agent can inspect connected services, manage users, build and publish voice flows, and place calls.</p>
        <Tabs defaultValue="codex">
          <TabsList aria-label="Coding agent" className="grid w-full grid-cols-2 group-data-[orientation=horizontal]/tabs:h-auto sm:flex sm:w-fit">
            {clients.map(({ id, name }) => <TabsTrigger key={id} value={id}>{name}</TabsTrigger>)}
          </TabsList>
          {clients.map(({ id, name, setup, value, login, command }) => (
            <TabsContent key={id} value={id}>
              <ol role="list" className="mt-2 space-y-4">
                <SetupStep number={1}>
                  {setup}
                  <CopyExample label={id === "others" ? "Copy MCP URL" : `Copy ${name} setup command`} value={value} />
                </SetupStep>
                <SetupStep number={2}>
                  {login}
                  {command && <CopyExample label={`Copy ${name} sign-in command`} value={command} />}
                </SetupStep>
                <SetupStep number={3}>
                  Sign in to VxPipe in your browser. Check which tenants your agent can access and what it can do. If you agree, choose <strong>Allow connection</strong>.
                </SetupStep>
              </ol>
            </TabsContent>
          ))}
        </Tabs>
        <div className="border-t border-[var(--admin-line)] pt-3">
          <a href="https://vxpipe.com/docs/skills" target="_blank" rel="noreferrer" className="font-semibold underline underline-offset-4">
            Get the vxpipe-flow-editor skill
          </a>
          <p>Install this skill to help your agent use the VxPipe Platform MCP to create and edit flows.</p>
        </div>
      </div>
    </section>
  );
}

function SetupStep({ number, children }: { number: number; children: React.ReactNode }) {
  return (
    <li className="flex items-start gap-2.5">
      <span aria-hidden="true" className="flex size-6 shrink-0 items-center justify-center rounded-full bg-muted text-xs font-semibold">{number}</span>
      <div className="min-w-0 flex-1">{children}</div>
    </li>
  );
}

function CopyExample({ label, value }: { label: string; value: string }) {
  return <div className="mt-2 flex flex-wrap items-center gap-2 rounded-sm border border-[var(--admin-line)] bg-[var(--admin-bg)] p-2 sm:p-3 max-sm:[&_.copy-button-label]:sr-only">
    <code className="min-w-0 flex-1 basis-44 whitespace-pre-wrap text-xs leading-5 [overflow-wrap:anywhere]">{value}</code>
    <CopyButton value={value} aria-label={label} compact />
  </div>;
}
