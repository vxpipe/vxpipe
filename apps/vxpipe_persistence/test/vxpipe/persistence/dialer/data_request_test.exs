defmodule Vxpipe.Persistence.Dialer.DataRequestTest do
  use Vxpipe.Persistence.DataCase, async: true
  alias Vxpipe.CallEngine.DataRequest.{Attempt, Payload}
  alias Vxpipe.Calls.DataDestinations
  alias Vxpipe.Persistence.{DataDestinationStore, DataRequestStore}
  alias Vxpipe.Persistence.Dialer.Store
  alias Vxpipe.Persistence.Schema.DataRequest
  alias Vxpipe.Persistence.Test.{DataRequestRegistration, DialerFixture}

  setup do
    tenant = DataRequestRegistration.tenant("Private")
    %{run: run, scope: scope, now: now} = DialerFixture.active(tenant.key)
    fixture = DataRequestRegistration.create(tenant)

    request =
      Map.merge(fixture.request, %{
        call_id: run.run_id,
        room_id: run.room_id,
        incarnation_id: run.incarnation_id,
        draft: %{flow_id: "42", draft_id: 3},
        requested_at: now,
        expires_at: DateTime.add(now, 60)
      })

    Map.merge(fixture, %{private: request, run: run, scope: scope, now: now})
  end

  test "a registered operation belongs exclusively to a pinned run and cascades only with it",
       %{private: request, pin: pin, run: run} = ctx do
    assert {:ok, _} = DataRequestStore.register(Repo, pin, ctx.request)
    req = %{request | id: Ecto.UUID.generate(), token_digest: :crypto.strong_rand_bytes(32)}
    assert {:ok, %{caller_id_number: "+1234567890"}} = DataRequestStore.register(Repo, pin, req)
    assert {:ok, _} = DataRequestStore.register(Repo, pin, req)
    assert {:error, :conflict} = DataRequestStore.register(Repo, pin, request)

    assert {:error, :conflict} =
             DataRequestStore.register(Repo, pin, %{req | activation_id: "new"})

    assert %{call_id: nil, dialer_run_id: run_id} = Repo.get!(DataRequest, req.id)
    assert run_id == run.run_id
    assert :ok = DataRequestStore.deliverable(Repo, pin, req.id, run_id)
    assert {:error, :not_found} = DataRequestStore.deliverable(Repo, pin, ctx.request.id, run_id)

    assert {:error, :not_found} =
             DataRequestStore.deliverable(Repo, pin, req.id, Ecto.UUID.generate())

    assert {:error, :not_found} = DataRequestStore.fetch(Repo, ctx.request.token_digest, req.id)
    receipt = DataRequestRegistration.committed(req)
    digest = :crypto.hash(:sha256, "private-receipt")
    assert {:ok, ^receipt} = DataRequestStore.record(Repo, pin, digest, receipt)
    assert {:ok, ^receipt} = DataRequestStore.record(Repo, pin, digest, receipt)

    assert {:error, :conflict} =
             DataRequestStore.record(Repo, pin, :crypto.strong_rand_bytes(32), receipt)

    assert {:ok,
            %{
              destination: ^pin,
              target: target,
              owner: node,
              receipt: ^receipt,
              origin: :flow_editor_dialer
            }} =
             DataRequestStore.fetch(Repo, req.token_digest, req.id)

    assert node == run.owner
    assert target == Map.take(req, Map.keys(ctx.route))
    assert {:ok, _} = Store.stop(Repo, ctx.scope, run.id, :hangup, ctx.now)
    assert {:error, :not_found} = DataRequestStore.fetch(Repo, req.token_digest, req.id)
    assert {:error, :not_found} = DataRequestStore.deliverable(Repo, pin, req.id, run_id)
    assert {:error, :not_found} = DataRequestStore.record(Repo, pin, digest, receipt)
    assert {:ok, 1} = Store.purge(Repo, run.expires_at, 20)
    refute Repo.get(DataRequest, req.id)
    assert {:ok, _} = DataRequestStore.fetch(Repo, ctx.request.token_digest, ctx.request.id)
    assert {:error, :not_found} = DataRequestStore.register(Repo, pin, req)
  end

  test "draft requests sign the exact frozen caller and revision on redelivery and fresh starts",
       ctx do
    options = [
      data_request_repository: {DataRequestStore, Repo},
      data_destination_repository: {DataDestinationStore, ctx.ctx}
    ]

    assert {:ok, %{public_keys: ["whpk_" <> key]}} =
             DataDestinationStore.verification(ctx.ctx, ctx.pin.tenant)

    messages =
      for revision <- [1, 3, 3, 4] do
        %{run: run, now: now, scope: scope} =
          DialerFixture.active(ctx.pin.tenant, revision: revision)

        options = Keyword.put(options, :dialer_run_id, run.run_id)

        flow = %{
          name: "Entry",
          flow_id: run.draft.flow_id,
          draft: true,
          draft_id: run.draft.revision
        }

        attempt =
          struct!(
            Attempt,
            Map.merge(ctx.route, %{
              id: Ecto.UUID.generate(),
              call_id: run.run_id,
              room_id: run.room_id,
              incarnation_id: run.incarnation_id,
              requested_at: now,
              expires_at: DateTime.add(now, 60),
              deadline: 0,
              connection: make_ref(),
              caller_id: "part_caller",
              caller_messages: [],
              variables: %{},
              revisions: %{},
              retry?: false,
              binding: %{flow: flow, destination: ctx.pin}
            })
          )

        assert {:ok, facts} = DataDestinations.register(options, attempt)
        assert {:ok, bytes} = Payload.encode(attempt, facts)

        for time <- [1_780_924_201, 1_780_924_202] do
          assert {:ok, headers} = DataDestinations.sign(options, ctx.pin, attempt.id, bytes, time)
          assert "v2a," <> signature = Map.fetch!(Map.new(headers), "webhook-signature")
          digest = :crypto.hash(:sha256, Enum.join([ctx.pin.id, attempt.id, time, bytes], "."))

          assert :crypto.verify(:eddsa, :none, digest, Base.decode64!(signature), [
                   Base.decode64!(key),
                   :ed25519
                 ])
        end

        assert {:ok, _} = Store.stop(Repo, scope, run.id, :hangup, now)

        assert {:error, _} =
                 DataDestinations.sign(options, ctx.pin, attempt.id, bytes, 1_780_924_203)

        payload = JSON.decode!(bytes)
        assert payload["caller"]["phone_number"] == "+1234567890"

        assert payload["flow"] == %{
                 "name" => "Entry",
                 "flow_id" => "42",
                 "draft" => true,
                 "draft_id" => revision
               }

        payload["request_id"]
      end

    assert length(Enum.uniq(messages)) == 4
  end

  test "blocked reads cannot release a signature, callback or receipt after a deadline",
       %{private: req, pin: pin, run: run} do
    assert {:ok, _} = DataRequestStore.register(Repo, pin, req)

    assert {:error, :not_found} =
             DataRequestStore.deliverable(__MODULE__, pin, req.id, run.run_id)

    assert {:error, :not_found} = DataRequestStore.fetch(__MODULE__, req.token_digest, req.id)

    assert {:error, :not_found} =
             DataRequestStore.record(
               __MODULE__,
               pin,
               :crypto.strong_rand_bytes(32),
               DataRequestRegistration.committed(req)
             )

    assert is_nil(Repo.get!(DataRequest, req.id).response_digest)
  end

  test "registration cannot release caller facts after waiting for transaction commit",
       %{private: req, pin: pin} do
    assert {:error, :not_found} = DataRequestStore.register(__MODULE__, pin, req)
  end

  # Simulate the deadline passing between the query's selection and release.
  def exists?(query, opts), do: Repo.exists?(query, opts)
  def insert_all(schema, attrs, opts), do: Repo.insert_all(schema, attrs, opts)

  def transaction(fun, opts) do
    case Repo.transaction(fun, opts) do
      {:ok, {value, %DateTime{}}} -> {:ok, {value, DateTime.add(DateTime.utc_now(), -1)}}
      result -> result
    end
  end

  def rollback(reason), do: Repo.rollback(reason)
  def update!(change, opts), do: Repo.update!(change, opts)

  def one(query, opts) do
    expired = DateTime.add(DateTime.utc_now(), -1)

    case Repo.one(query, opts) do
      %DateTime{} -> expired
      {row, %DateTime{}} -> {row, expired}
      result -> result
    end
  end

  test "wrong pins and mismatched or expired runs cannot register or authorize delivery",
       %{private: request, pin: pin, run: run, ctx: ctx, now: now} do
    %{run: expired} = DialerFixture.active(pin.tenant, now: DateTime.add(now, -90))

    for override <- [
          %{draft: %{flow_id: "43", draft_id: 3}},
          %{draft: %{flow_id: "42", draft_id: 2}},
          %{room_id: Ecto.UUID.generate()},
          %{incarnation_id: "old"},
          %{tenant_id: "wrong"},
          %{
            call_id: expired.run_id,
            room_id: expired.room_id,
            incarnation_id: expired.incarnation_id
          }
        ] do
      assert {:error, :not_found} =
               DataRequestStore.register(Repo, pin, Map.merge(request, override))
    end

    assert {:error, :not_found} =
             DataRequestStore.register(Repo, pin, Map.delete(request, :draft))

    assert {:ok, _} = DataRequestStore.register(Repo, pin, request)
    assert :ok = DataDestinationStore.disable(ctx, pin.tenant, pin.id)
    assert {:error, :not_found} = DataRequestStore.fetch(Repo, request.token_digest, request.id)
    assert {:error, :not_found} = DataRequestStore.deliverable(Repo, pin, request.id, run.run_id)
  end
end
