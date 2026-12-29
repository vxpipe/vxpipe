defmodule Vxpipe.Persistence.Integration.EditorCreationTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias Vxpipe.Calls.{FlowAuthoring, PublicId}
  alias Vxpipe.Identity.Principal
  alias Vxpipe.Persistence.{CredentialStore, FlowStore, Repo, TestTelephonyAdmissionFixture}
  alias Vxpipe.Persistence.Schema.Tenant

  @moduletag :integration

  test "concurrent first saves compile separately and still acknowledge just one stored revision" do
    tenant =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.insert!(
          Tenant.changeset(%Tenant{}, %{key: PublicId.tenant_key(), name: "Editor creation"})
        )
      end)

    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Repo.delete!(tenant) end) end)

    principal = %Principal{
      user_public_id: PublicId.uuid(),
      session_public_id: PublicId.uuid(),
      account_kind: :member,
      grants: MapSet.new(["flows.write"]),
      assigned_tenants: %{tenant.key => :read_write},
      all_tenant_actions: MapSet.new()
    }

    source =
      put_in(TestTelephonyAdmissionFixture.source(), [:participants, "caller", :connection], %{
        service: "web",
        mode: "receive",
        admission: "start_call"
      })

    parent = self()

    options = [
      credential_repository: {CredentialStore, Repo},
      flow_repository: {FlowStore, Repo},
      registries: %{host_tools: %{}},
      editor_creation_id: PublicId.uuid(),
      uuid_generator: fn ->
        send(parent, {:compiled, self()})

        receive do
          :commit -> PublicId.uuid()
        after
          5_000 -> flunk("test did not release concurrent saves")
        end
      end
    ]

    workers =
      for _ <- 1..2 do
        start_supervised!(
          {Task,
           fn ->
             result =
               Sandbox.unboxed_run(Repo, fn ->
                 FlowAuthoring.save(principal, tenant.key, source, options)
               end)

             send(parent, {:done, self(), result})
           end},
          id: make_ref()
        )
      end

    for pid <- workers, do: assert_receive({:compiled, ^pid}, 3_000)
    for pid <- workers, do: send(pid, :commit)

    ids =
      for pid <- workers do
        assert_receive {:done, ^pid, result}, 5_000
        assert {:ok, %{flow_id: id, revision: 1}} = result
        id
      end

    assert [id] = Enum.uniq(ids)

    Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, [^id]} = FlowStore.find_by_original_name(Repo, tenant.key, source.name)
      assert {:ok, 2} = FlowStore.next_revision(Repo, tenant.key, id)
    end)
  end
end
