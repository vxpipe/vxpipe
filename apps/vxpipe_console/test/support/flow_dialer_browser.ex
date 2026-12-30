defmodule Vxpipe.Console.Test.FlowDialerBrowser do
  @moduledoc "Production editor and session on loopback with local speech providers."
  import ExUnit.Callbacks

  alias Vxpipe.{Calls, CallEngine}
  alias Vxpipe.Console.{Endpoint, ProductAPIAuthentication}
  alias Vxpipe.Console.Test.{FlowDialer, FlowDialerHTTP, StructuredBrowserDriver}
  alias Vxpipe.Gateway.HTTP.Mount
  alias Vxpipe.Identity.Argon2Hasher
  alias Vxpipe.Persistence.Schema.DialerRun

  alias Vxpipe.Persistence.{
    AdminStore,
    CredentialKeyring,
    IdentityAttemptStore,
    IdentityInstallationStore,
    ProviderCredentialStore,
    Repo,
    TelephonyServiceStore
  }

  def run_browser(ctx, scenario) do
    command = open(ctx)

    try do
      scenario.(command)
    after
      # Admission may have succeeded before Chrome can see a connected
      # status. Drain this site's requests while the sandbox is still open.
      stop_supervised!(:dialer_browser_site)

      for run <- Repo.all_by(DialerRun, tenant_key: ctx.tenant, flow_id: ctx.scope.flow_id),
          run.run_id != nil,
          do: FlowDialer.track(run)
    end
  end

  defp open(ctx) do
    FlowDialerHTTP.mounted(ctx)
    configure(ctx)
    password = Base.url_encode64(:crypto.strong_rand_bytes(22))
    {:ok, hash} = Argon2Hasher.hash(password)
    Repo.update!(Ecto.Changeset.change(ctx.user, password_hash: hash))

    server =
      start_supervised!({Bandit, plug: Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: :dialer_browser_site
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    origin = "http://127.0.0.1:#{port}"
    session = "dialer-" <> Base.encode16(:crypto.strong_rand_bytes(10))
    command = &command(session, &1)
    on_exit(fn -> command.(["close"]) end)

    arguments =
      Enum.join(
        [
          "--no-sandbox",
          "--use-file-for-fake-audio-capture=#{StructuredBrowserDriver.quiet_microphone()}",
          "--use-fake-device-for-media-stream",
          "--use-fake-ui-for-media-stream",
          "--mute-audio",
          "--disable-background-networking"
        ],
        ","
      )

    command.(["--args", arguments, "open", origin <> "/auth/login"])
    command.(["set", "viewport", "1360", "900"])
    command.(["find", "label", "Email", "fill", ctx.user.email])
    command.(["find", "label", "Password", "fill", password])
    click(command, "Sign in")
    wait_for(command, "!location.pathname.startsWith('/auth/')")
    command.(["open", origin <> "/admin/tenants/#{ctx.tenant}/flows/#{ctx.scope.flow_id}"])
    command.(["wait", "button[aria-label=Dialer]"])

    for probe <- ["structured_browser_probe.js", "flow_dialer_probe.js"] do
      evaluate(command, File.read!(Path.expand("../fixtures/#{probe}", __DIR__)))
    end

    command
  end

  defp configure(ctx) do
    {:ok, ring} = CredentialKeyring.new("editor", %{"editor" => :crypto.strong_rand_bytes(32)})

    # A phone scenario has already provisioned its services with a test keyring.
    options =
      [
        provider_credential_repository: {ProviderCredentialStore, [repo: Repo, keyring: ring]},
        admin_repository: {AdminStore, Repo},
        telephony_service_repository: {TelephonyServiceStore, [repo: Repo, keyring: ring]}
      ]
      |> Keyword.merge(ctx.options)

    settings = Application.fetch_env!(:vxpipe_call_engine, CallEngine.Application)
    original = Application.fetch_env!(:vxpipe_calls, Calls)

    on_exit(fn ->
      Application.put_env(:vxpipe_calls, Calls, original)
      Application.put_env(:vxpipe_call_engine, CallEngine.Application, settings)
    end)

    model = {CallEngine.TestAgentRuntimeModelProvider, [owner: self()]}

    Application.put_env(
      :vxpipe_call_engine,
      CallEngine.Application,
      Keyword.update!(settings, :agent_runtime, &Keyword.put(&1, :fixture, model))
    )

    Application.put_env(:vxpipe_calls, Calls, Keyword.merge(original, options))
    # FlowDialerHTTP restores the mount and identity dependencies on exit.
    dependencies = Application.fetch_env!(:vxpipe_identity, :dependencies)

    Application.put_env(
      :vxpipe_identity,
      :dependencies,
      Map.merge(dependencies, %{
        hasher: Argon2Hasher,
        attempts: IdentityAttemptStore,
        installations: IdentityInstallationStore
      })
    )

    mount =
      Mount.init(
        call_admission: [enabled: true, backend: {Vxpipe.Gateway.CallAdmission, options}],
        flow_reads: [
          enabled: true,
          browser_auth: {ProductAPIAuthentication, []},
          calls_options: options
        ],
        flow_authoring: [
          enabled: true,
          browser_auth: {ProductAPIAuthentication, []},
          backend: {Vxpipe.Gateway.FlowAuthoring, options}
        ]
      )

    Phoenix.Config.put(Endpoint, :gateway_mount, mount)
  end

  def click(command, label),
    do: command.(["find", "role", "button", "click", "--name", label, "--exact"])

  def revoke_editing(ctx) do
    import Ecto.Query, only: [from: 2]
    alias Vxpipe.Persistence.Schema.IdentityRolePermission

    {1, _} =
      Repo.delete_all(
        from(grant in IdentityRolePermission,
          where: grant.role_id == ^ctx.role.id and grant.permission_key == "flows.write"
        )
      )
  end

  def evaluate(command, expression), do: command.(["eval", expression])
  def wait_for(command, condition), do: command.(["wait", "--fn", condition])

  defp command(session, arguments) do
    chrome = System.find_executable("agent-browser") || raise "agent-browser is required"

    {output, status} =
      System.cmd("setsid", ["--wait", chrome, "--session", session, "--json" | arguments],
        stderr_to_stdout: true,
        env: [{"AGENT_BROWSER_DEFAULT_TIMEOUT", "12000"}]
      )

    case {status, JSON.decode(output)} do
      {0, {:ok, %{"success" => true, "data" => data}}} -> Map.get(data, "result", data)
      _ -> raise "Dialer Chrome command #{hd(arguments)} failed (#{status})"
    end
  end
end
