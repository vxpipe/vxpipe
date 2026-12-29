defmodule Vxpipe.Persistence.Dialer.TransferTest do
  use Vxpipe.Persistence.DataCase, async: true
  alias Vxpipe.CallEngine.Telephony.OutboundLegRequest
  alias Vxpipe.Calls.Dialer.Transfers
  alias Vxpipe.Calls.PublicId
  alias Vxpipe.Persistence.Dialer.{Store, TransferStore}
  alias Vxpipe.Persistence.Schema.DialerTransfer
  alias Vxpipe.Persistence.Test.DialerFixture

  setup do
    ctx = DialerFixture.active("tenant-test12345")

    request =
      struct(OutboundLegRequest, %{
        tenant_id: ctx.run.draft.tenant_key,
        actor_id: "flow",
        call_id: ctx.run.run_id,
        room_id: ctx.run.room_id,
        incarnation_id: ctx.run.incarnation_id,
        participant_id: "support",
        service_id: "telnyx-staff",
        from: "+15551112222",
        to: "+15552223333",
        room_owner: self()
      })

    Map.merge(ctx, %{
      request: Map.put(request, :dialer_operation, :crypto.strong_rand_bytes(32)),
      options: [dialer_transfer_repository: {TransferStore, Repo}]
    })
  end

  test "a command can reserve only one carrier leg, even after a lost response", ctx do
    id = "leg-one"
    request = ctx.request
    assert {:ok, guard} = Transfers.register(ctx.options, ctx.run.run_id, request, id)
    assert guard.expires_at == ctx.run.expires_at
    assert guard.lease_until == ctx.run.lease_until

    assert {:error, :already_submitted} =
             Transfers.register(ctx.options, ctx.run.run_id, request, id)

    assert {:error, :already_submitted} =
             Transfers.register(ctx.options, ctx.run.run_id, request, "leg-two")

    assert {:error, :already_submitted} =
             Transfers.register(
               ctx.options,
               ctx.run.run_id,
               %{request | participant_id: "other"},
               "leg-three"
             )

    assert %{participant_id: "support", service_id: "telnyx-staff"} =
             row = Repo.get!(DialerTransfer, id)

    assert row.run_id == ctx.run.run_id
    refute inspect(Map.from_struct(row)) =~ request.to
    assert {:ok, _} = Store.stop(Repo, ctx.scope, ctx.run.id, :hangup, ctx.now)
    next = %{request | dialer_operation: :crypto.strong_rand_bytes(32)}
    assert {:error, _} = Transfers.register(ctx.options, ctx.run.run_id, next, "late")
    assert {:ok, 1} = Store.purge(Repo, ctx.run.expires_at, 25)
    refute Repo.get(DialerTransfer, id)
    assert {:error, _} = Transfers.register(ctx.options, ctx.run.run_id, next, "revived")
  end

  test "wrong run, caller, provider authority and stale identity cannot start a transfer", ctx do
    for changes <- [
          %{tenant_id: "other"},
          %{call_id: PublicId.uuid()},
          %{room_id: PublicId.uuid()},
          %{incarnation_id: "rinc-other"},
          %{purpose: :initial},
          %{dialer_operation: nil},
          %{from: "+1234567890"},
          %{room_owner: nil}
        ] do
      request = Map.merge(ctx.request, changes)

      assert {:error, _} =
               Transfers.register(ctx.options, ctx.run.run_id, request, PublicId.uuid())
    end

    assert {:error, _} = Transfers.register(ctx.options, PublicId.uuid(), ctx.request, "other")
    assert Repo.aggregate(DialerTransfer, :count) == 0
  end
end
