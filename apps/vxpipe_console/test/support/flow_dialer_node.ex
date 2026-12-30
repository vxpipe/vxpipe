defmodule Vxpipe.Console.Test.FlowDialerNode do
  @moduledoc "Private Console control through a Gateway in an independent BEAM."
  alias Vxpipe.Calls.Administration
  alias Vxpipe.Calls.Dialer.Meter
  alias Vxpipe.Console.Test.FlowDialer
  alias Vxpipe.Gateway.Dialer
  alias Vxpipe.Persistence.{CredentialKeyring, CredentialStore, FlowStore, Repo}
  alias Vxpipe.Persistence.Dialer.{Authority, Store, UsageStore}
  alias Vxpipe.Persistence.Test.MCPDatabaseNode

  def boot(repo, engine, index) do
    MCPDatabaseNode.boot(repo)
    Logger.configure(level: :warning)
    if index == 0, do: Ecto.Migrator.run(Repo, :up, all: true, log: false, migration_lock: false)

    {:ok, keyring} = CredentialKeyring.new("local", %{"local" => :crypto.strong_rand_bytes(32)})
    Application.put_env(:vxpipe_persistence, :webhook_keyring, keyring)
    Application.put_env(:vxpipe_call_engine, Vxpipe.CallEngine.Application, engine)
    Application.put_env(:vxpipe_gateway, Vxpipe.Gateway.Application, http: [enabled: false])
    {:ok, _} = Application.ensure_all_started(:vxpipe_gateway)
    {:ok, _} = Supervisor.start_child(MCPDatabaseNode.Supervisor, {Meter, options()})
    node()
  end

  def editor do
    opts = options()
    {:ok, tenant, _} = Administration.bootstrap_tenant("Dialer", [:admin], opts)
    %{principal: principal} = FlowDialer.editor(tenant.key)

    %{scope: scope} =
      FlowDialer.saved(
        %{principal: principal, tenant: tenant.key, tab: Ecto.UUID.generate(), options: opts},
        FlowDialer.menu()
      )

    scope
  end

  def crash_owner(id) do
    [{pid, _}] = Registry.lookup(Dialer.Registry, id)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, :killed} -> :ok
    after
      2_000 -> :timeout
    end
  end

  def call(action, args), do: apply(Dialer, action, args ++ [options()])

  defp options do
    [
      credential_repository: {CredentialStore, Repo},
      flow_repository: {FlowStore, Repo},
      registries: %{host_tools: %{}},
      dialer_authority: {Authority, Repo},
      dialer_repository: {Store, Repo},
      dialer_usage_repository: {UsageStore, Repo},
      speech_runtime: Vxpipe.CallEngine.TestCallStartup.speech_runtime()
    ]
  end
end
