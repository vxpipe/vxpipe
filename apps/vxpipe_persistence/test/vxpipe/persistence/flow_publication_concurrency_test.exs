defmodule Vxpipe.Persistence.FlowPublicationConcurrencyTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias Vxpipe.Persistence.{Repo, FlowStore}
  alias Vxpipe.Persistence.Schema.{Flow, FlowRevision, FlowPublication, Tenant}

  test "same-revision duplicates advance once and concurrent legacy writers cannot undo selection" do
    {tenant, flow} =
      Sandbox.unboxed_run(Repo, fn ->
        tenant =
          Repo.insert!(
            Tenant.changeset(%Tenant{}, %{
              key: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false),
              name: "Publication policy"
            })
          )

        flow = Repo.insert!(Flow.changeset(%Flow{}, %{tenant_id: tenant.id}))

        for revision <- 1..3 do
          Repo.insert!(
            FlowRevision.changeset(%FlowRevision{}, %{
              flow_id: flow.id,
              revision: revision,
              schema_version: "20261128.01",
              source: live_three(revision),
              source_digest: String.duplicate("b", 64),
              compiled_metadata: %{},
              validation_errors: []
            })
          )
        end

        {tenant, flow}
      end)

    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Repo.delete!(tenant) end) end)

    publish = fn {revision, policy} ->
      Sandbox.unboxed_run(Repo, fn ->
        FlowStore.publish_revision(
          Repo,
          tenant.key,
          Integer.to_string(flow.id),
          revision,
          DateTime.utc_now(),
          policy
        )
      end)
    end

    assert {:ok, %{publication: %{version: 1}}} = publish.({1, :legacy})

    results =
      [{1, :selected}, {1, :selected}]
      |> Task.async_stream(publish, max_concurrency: 2, timeout: 15_000)
      |> Enum.to_list()

    assert length(results) == 2

    for result <- results do
      assert {:ok, {:ok, %{publication: %{version: 2, transcript_policy: "selected"}}}} = result
    end

    assert [{:ok, {:ok, %{publication: %{version: 3}}}}, {:ok, {:error, :publication_downgrade}}] =
             [{2, :selected}, {3, :legacy}]
             |> Task.async_stream(publish, max_concurrency: 2, timeout: 15_000)
             |> Enum.to_list()

    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.all(
               from(p in FlowPublication,
                 where: p.flow_id == ^flow.id,
                 order_by: p.version,
                 select: {p.version, p.transcript_policy}
               )
             ) ==
               [{1, nil}, {2, "selected"}, {3, "selected"}]

      assert Repo.get!(Flow, flow.id).published_version == 3
    end)
  end

  defp live_three(number) do
    %{
      "schema_version" => "20261128.01",
      "name" => "Source #{number}",
      "incoming_call" => %{"caller" => "caller", "handled_by" => "assistant"},
      "defaults" => %{
        "model_type" => "speech_to_speech",
        "capabilities" => %{
          "speech_to_text" => %{"provider" => "morse_code", "model" => "morse"},
          "llm" => %{"provider" => "fixture", "model" => "test"},
          "speech_to_speech" => %{
            "provider" => "fish_audio",
            "model" => "live-3",
            "options" => %{"voice" => "1c8ce946e6c847e6a3b32a88cce2a1e4"}
          }
        }
      },
      "participants" => %{
        "caller" => %{
          "type" => "human",
          "connection" => %{"service" => "web", "mode" => "receive", "admission" => "start_call"}
        },
        "assistant" => %{"type" => "agent", "prompt" => "Help."}
      }
    }
  end

  test "independent publication transactions serialize duplicate requests and version allocation" do
    {tenant, spec, revisions} =
      Sandbox.unboxed_run(Repo, fn ->
        tenant =
          Repo.insert!(
            Tenant.changeset(%Tenant{}, %{
              key: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false),
              name: "Publication concurrency"
            })
          )

        spec = Repo.insert!(Flow.changeset(%Flow{}, %{tenant_id: tenant.id}))

        revisions =
          for number <- 1..3 do
            Repo.insert!(
              FlowRevision.changeset(%FlowRevision{}, %{
                flow_id: spec.id,
                revision: number,
                schema_version: "20261128.01",
                source: live_three(number),
                source_digest: String.duplicate("a", 64),
                compiled_metadata: %{},
                validation_errors: []
              })
            )
          end

        {tenant, spec, revisions}
      end)

    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Repo.delete!(tenant) end) end)
    id = Integer.to_string(spec.id)

    publish = fn revision ->
      Sandbox.unboxed_run(Repo, fn ->
        FlowStore.publish_revision(Repo, tenant.key, id, revision, DateTime.utc_now())
      end)
    end

    duplicates =
      Task.async_stream([1, 1], publish, max_concurrency: 2, timeout: 15_000) |> Enum.to_list()

    assert length(duplicates) == 2

    for result <- duplicates do
      assert {:ok, {:ok, publication}} = result
      assert publication.publication.version == 1
    end

    results =
      Task.async_stream([2, 3], publish, max_concurrency: 2, timeout: 15_000) |> Enum.to_list()

    assert Enum.all?(results, &match?({:ok, {:ok, _}}, &1))

    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.all(
               from(p in FlowPublication,
                 where: p.flow_id == ^spec.id,
                 order_by: p.version,
                 select: {p.version, p.transcript_policy}
               )
             ) == [{1, "selected"}, {2, "selected"}, {3, "selected"}]

      assert Repo.get!(Flow, spec.id).published_version == 3

      assert Enum.map(revisions, &Repo.get!(FlowRevision, &1.id).source) ==
               Enum.map(revisions, & &1.source)
    end)
  end
end
