defmodule Vxpipe.Console.Test.FlowDialer do
  @moduledoc false
  import ExUnit.Callbacks
  import ExUnit.Assertions

  alias ExWebRTC.{MediaStreamTrack, PeerConnection}
  alias Vxpipe.Calls.{Administration, Flows, PublicId}
  alias Vxpipe.Calls.Dialer.{Meter, Scope}
  alias Vxpipe.Gateway.Dialer
  alias Vxpipe.Identity.{Sessions, Tokens}

  alias Vxpipe.Persistence.{
    CredentialStore,
    FlowStore,
    IdentityRoleStore,
    IdentitySessionStore,
    IdentityUserStore,
    Repo
  }

  alias Vxpipe.Persistence.Dialer.{Authority, Store, UsageStore, TransferStore}

  alias Vxpipe.Persistence.Schema.{
    AuthenticationInstallation,
    IdentityRole,
    IdentityRolePermission,
    IdentityUser,
    IdentityMembership,
    Tenant
  }

  def setup_editor(sandbox_options \\ []) do
    if is_nil(Process.whereis(Repo)), do: start_supervised!(Repo)
    sandbox = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, [shared: true] ++ sandbox_options)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(sandbox) end)

    options = [
      credential_repository: {CredentialStore, Repo},
      flow_repository: {FlowStore, Repo},
      registries: %{host_tools: %{}}
    ]

    {:ok, tenant, _} = Administration.bootstrap_tenant("Dialer", [:admin], options)
    with_editor(%{tenant: tenant.key, options: options})
  end

  def with_editor(ctx) do
    meter = start_supervised!({Meter, name: nil, dialer_usage_repository: {UsageStore, Repo}})

    options =
      Keyword.merge(ctx.options,
        dialer_authority: {Authority, Repo},
        dialer_repository: {Store, Repo},
        dialer_usage_repository: {UsageStore, Repo},
        dialer_transfer_repository: {TransferStore, Repo},
        dialer_meter: meter,
        dialer_check_ms: 100,
        speech_runtime: Vxpipe.CallEngine.TestCallStartup.speech_runtime()
      )

    ctx |> Map.merge(editor(ctx.tenant)) |> Map.merge(%{options: options, tab: PublicId.uuid()})
  end

  def editor(tenant_key, grants \\ ~w(flows.read flows.write), access \\ "read_write") do
    id = Ecto.UUID.generate()

    role =
      Repo.insert!(
        IdentityRole.ordinary_changeset(%IdentityRole{}, %{
          public_id: Ecto.UUID.generate(),
          slug: "dialer-" <> id,
          name: "Test flow editor"
        })
      )

    for grant <- grants do
      Repo.insert_all(IdentityRolePermission, [
        %{
          role_id: role.id,
          permission_key: grant,
          scope: "assigned_tenants"
        }
      ])
    end

    user =
      Repo.insert!(
        IdentityUser.changeset(%IdentityUser{}, %{
          public_id: id,
          email: "editor-#{id}@example.test",
          normalized_email: "editor-#{id}@example.test",
          role_id: role.id,
          password_hash: "synthetic-hash"
        })
      )

    tenant = Repo.get_by!(Tenant, key: tenant_key)

    Repo.insert!(
      IdentityMembership.changeset(%IdentityMembership{}, %{
        user_id: user.id,
        tenant_id: tenant.id,
        access_level: access
      })
    )

    installation = Repo.get!(AuthenticationInstallation, "default")

    if is_nil(installation.setup_completed_at) do
      installation
      |> Ecto.Changeset.change(
        setup_completed_at: DateTime.utc_now(),
        initial_superadmin_user_id: user.id
      )
      |> Repo.update!()
    end

    {:ok, %{token: token, digest: digest}} = Tokens.generate()

    {:ok, _} =
      IdentitySessionStore.create(%{
        user_public_id: id,
        public_id: Ecto.UUID.generate(),
        digest: digest,
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      })

    {:ok, principal} =
      Sessions.authenticate(
        %{users: IdentityUserStore, roles: IdentityRoleStore, sessions: IdentitySessionStore},
        token
      )

    %{principal: principal, token: token, role: role, user: user, digest: digest}
  end

  def source do
    %{
      schema_version: Vxpipe.CallEngine.Flow.schema_version(),
      name: "Test desk",
      incoming_call: %{caller: "visitor", handled_by: "agent"},
      wait_sounds: %{call_setup: nil},
      defaults: %{
        model_type: "llm",
        capabilities: %{
          speech_to_text: %{provider: "morse_code", model: "morse"},
          llm: %{provider: "fixture", model: "test:scripted"},
          text_to_speech: %{provider: "morse_code", model: "morse"}
        }
      },
      participants: %{
        "visitor" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "agent" => %{
          type: "agent",
          prompt:
            "Ask what the caller needs. Confirm the request before changing their appointment and explain the next steps.",
          first_message: %{mode: "wait_for_input"},
          tools: %{},
          transfers: []
        }
      }
    }
  end

  def saved(ctx, source \\ source()) do
    {:ok, saved} = Flows.save(ctx.tenant, source, ctx.options)
    {:ok, scope} = Scope.new(ctx.principal, ctx.tenant, saved.flow_id, 1, ctx.tab)
    Map.merge(ctx, %{scope: scope, source: source})
  end

  def ready(ctx) do
    assert {:ok, attempt} = Dialer.prepare(ctx.scope, ctx.options)
    assert attempt.state == :prepared
    assert {:ok, run} = Dialer.start(ctx.scope, attempt.id, ctx.options)
    track(run)
    await(ctx, run.id, :awaiting_offer)
  end

  def make_offer(direction \\ :sendrecv) do
    client =
      start_supervised!({PeerConnection, [ice_servers: [], controlling_process: self()]},
        id: make_ref()
      )

    :ok = PeerConnection.controlling_process(client, self())
    {:ok, channel} = PeerConnection.create_data_channel(client, "chat", ordered: true)

    {:ok, _} =
      PeerConnection.add_transceiver(
        client,
        if(direction == :recvonly, do: :audio, else: MediaStreamTrack.new(:audio)),
        direction: direction
      )

    {:ok, offer} = PeerConnection.create_offer(client)
    :ok = PeerConnection.set_local_description(client, offer)
    assert_receive {:ex_webrtc, ^client, {:ice_gathering_state_change, :complete}}, 5_000
    {client, channel.ref, PeerConnection.get_local_description(client)}
  end

  def connect(client, channel, answer) do
    join_caller(client, channel, answer)
    assert_receive {:ex_webrtc, ^client, {:data, ^channel, payload}}, 8_000
    assert %{"id" => "setup-ready", "type" => "bot-ready"} = JSON.decode!(payload)
  end

  def join_caller(client, channel, answer) do
    :ok = PeerConnection.set_remote_description(client, answer)
    assert_receive {:ex_webrtc, ^client, {:data_channel_state_change, ^channel, :open}}, 5_000

    :ok =
      PeerConnection.send_data(
        client,
        channel,
        JSON.encode!(%{
          id: "setup-ready",
          label: "rtvi-ai",
          type: "client-ready",
          data: %{version: "2.1.0"}
        })
      )
  end

  def track(run) do
    on_exit(fn ->
      with [{pid, _}] <- Registry.lookup(Dialer.Registry, run.run_id) do
        DynamicSupervisor.terminate_child(Dialer.Supervisor, pid)
      end
    end)
  end

  def await(ctx, id, media, timeout \\ 4_000) do
    wait_until(
      fn ->
        case Dialer.status(ctx.scope, id, ctx.options) do
          {:ok, %{media: ^media} = status} -> {:ok, status}
          status -> status
        end
      end,
      fn
        {:ok, %{media: ^media} = status} -> status
        _ -> nil
      end,
      System.monotonic_time(:millisecond) + timeout
    )
  end

  def wait_until(fetch, match, deadline) do
    result = fetch.()

    case match.(result) do
      nil ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: flunk("Last dialer result #{inspect(result)}")

        receive do
          {:dialer_update, _} -> wait_until(fetch, match, deadline)
        after
          20 -> wait_until(fetch, match, deadline)
        end

      value ->
        value
    end
  end

  def menu do
    schema = %{
      "type" => "object",
      "properties" => %{
        "callback" => %{"type" => "boolean"},
        "billing" => %{"type" => "boolean"}
      },
      "additionalProperties" => false
    }

    source = source()
    receiver = source.participants["agent"]
    permissions = %{"order" => ["read", "write"]}
    key = fn path -> %{type: "variable", section: "order", path: [path]} end

    agent =
      Map.merge(receiver, %{
        variable_permissions: permissions,
        transfers: ["billing"],
        keypad_actions: %{
          caller: %{"1" => key.("callback"), "6" => %{type: "transfer", participant: "billing"}}
        }
      })

    billing =
      Map.merge(receiver, %{
        description: "Billing",
        prompt:
          "Ask which charge the caller wants to discuss. Confirm the invoice details and explain the next step for their billing request.",
        variable_permissions: permissions,
        keypad_actions: %{caller: %{"1" => key.("billing")}}
      })

    source
    |> Map.put(:call_variables, %{sections: %{"order" => %{schema: schema}}})
    |> put_in([:participants, "agent"], agent)
    |> put_in([:participants, "billing"], billing)
  end

  def settled(ctx, id, command) do
    wait_until(
      fn -> Dialer.key_status(ctx.scope, id, command.command_id, ctx.options) end,
      fn
        {:ok, %{status: status} = response} when status != :pending -> response
        _ -> nil
      end,
      System.monotonic_time(:millisecond) + 8_000
    )
  end

  def press(run, activation, n, key),
    do: %{
      run_id: run.run_id,
      command_id: "#{n}." <> PublicId.uuid(),
      activation_id: activation,
      sequence: n,
      key: key
    }
end
