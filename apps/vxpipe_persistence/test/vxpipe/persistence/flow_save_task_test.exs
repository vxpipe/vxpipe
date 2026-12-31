defmodule Vxpipe.Persistence.FlowSaveTaskTest do
  use Vxpipe.Persistence.DataCase, async: false
  alias Vxpipe.Calls
  alias Vxpipe.Persistence.{FlowStore, CredentialStore}
  alias Mix.Tasks.Vxpipe.Flow.Save

  setup do
    previous = Application.get_env(:vxpipe_calls, Calls)
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    Application.put_env(
      :vxpipe_calls,
      Calls,
      Keyword.merge(previous || [],
        credential_repository: {CredentialStore, Repo},
        flow_repository: {FlowStore, Repo},
        registries: %{host_tools: %{}}
      )
    )

    on_exit(fn ->
      Mix.shell(shell)

      if previous,
        do: Application.put_env(:vxpipe_calls, Calls, previous),
        else: Application.delete_env(:vxpipe_calls, Calls)
    end)

    {:ok, tenant, _} = Calls.bootstrap_tenant("CLI identity", [:admin])
    %{tenant: tenant}
  end

  test "publish reports the current model issues for a previously accepted draft", ctx do
    tenant = ctx.tenant.key

    incomplete =
      update_in(source(), ["defaults", "capabilities"], &Map.delete(&1, "speech_to_text"))

    assert {:ok, draft} = Calls.save_flow(tenant, incomplete)
    assert [issue] = draft.validation_errors
    id = draft.flow_id
    assert :ok = FlowStore.update_validation_errors(Repo, tenant, id, 1, [])

    assert {:ok, _} =
             FlowStore.publish_revision(Repo, tenant, id, 1, DateTime.utc_now(), :legacy)

    error =
      assert_raise Mix.Error, fn ->
        Mix.Tasks.Vxpipe.Flow.Publish.run([
          "--tenant",
          tenant,
          "--flow-id",
          id,
          "--revision",
          "1"
        ])
      end

    assert "Vxpipe operation failed: flow_not_publishable " <> body = error.message

    assert %{
             "validation_errors" => [
               %{
                 "code" => "missing_model_selection",
                 "path" => ~w(defaults capabilities speech_to_text),
                 "reason" => reason
               }
             ]
           } = JSON.decode!(body)

    assert reason =~ "caller speech recognition"

    assert {:ok, %{publication: %{version: 1}, validation_errors: [^issue]}} =
             FlowStore.fetch_published_revision(Repo, tenant, id)
  end

  @tag :tmp_dir
  test "the ID flag references an existing spec and cannot set the ID of a new one", ctx do
    path = Path.join(ctx.tmp_dir, "source.json")

    source = source()
    File.write!(path, JSON.encode!(source))
    args = ["--tenant", ctx.tenant.key, "--file", path]
    assert_raise Mix.Error, ~r/not_found/, fn -> Save.run(args ++ ["--flow-id", "new"]) end
    assert {:error, :not_found} = Calls.fetch_flow(ctx.tenant.key, "new", 1)
    Save.run(args)
    assert_receive {:mix_shell, :info, [json]}
    first = JSON.decode!(json)
    id = first["flow_id"]
    assert id =~ ~r/\A[1-9][0-9]*\z/
    Save.run(args ++ ["--flow-id", id])
    assert_receive {:mix_shell, :info, [updated]}
    assert JSON.decode!(updated)["flow_id"] == id
    assert JSON.decode!(updated)["revision"] == 2
  end

  @tag :tmp_dir
  test "save, publish and read back conversational models with distinct active credentials",
       ctx do
    tenant = ctx.tenant.key
    alias Vxpipe.Persistence.{CredentialKeyring, ProviderCredentialStore}
    {:ok, keyring} = CredentialKeyring.new("cli", %{"cli" => :crypto.strong_rand_bytes(32)})

    options =
      Application.fetch_env!(:vxpipe_calls, Calls)
      |> Keyword.put(
        :provider_credential_repository,
        {ProviderCredentialStore, [repo: Repo, keyring: keyring]}
      )

    Application.put_env(:vxpipe_calls, Calls, options)

    for {provider, name} <- [
          {"openai", "replies"},
          {"fish_audio", "voice"},
          {"google", "voice"},
          {"openai", "voice"}
        ] do
      assert {:ok, _} =
               Calls.ProviderCredentials.provision(
                 tenant,
                 provider,
                 name,
                 "api_key",
                 %{"api_key" => "synthetic"},
                 options
               )
    end

    path = Path.join(ctx.tmp_dir, "speech.json")

    speech = %{
      "provider" => "fish_audio",
      "model" => "realtime-1-mini",
      "credential_name" => "voice"
    }

    mini =
      Map.put(source(), "defaults", %{
        "model_type" => "speech_to_speech",
        "capabilities" => %{"speech_to_speech" => speech}
      })

    live =
      mini
      |> put_in(["defaults", "capabilities", "speech_to_speech", "model"], "live-3")
      |> put_in(["defaults", "capabilities", "llm"], %{
        "provider" => "openai",
        "model" => "gpt-6-luna",
        "credential_name" => "replies"
      })

    args = ["--tenant", tenant]

    native =
      for {provider, model, _} <- Vxpipe.Providers.LiveModels.conversational_speech(),
          provider != "fish_audio" do
        selection = %{"provider" => provider, "model" => model, "credential_name" => "voice"}
        put_in(mini, ["defaults", "capabilities", "speech_to_speech"], selection)
      end

    for definition <- [mini, live | native] do
      File.write!(path, JSON.encode!(definition))
      Save.run(args ++ ["--file", path])
      assert_receive {:mix_shell, :info, [saved]}
      assert %{"flow_id" => id, "validation_errors" => []} = JSON.decode!(saved)
      read = args ++ ["--flow-id", id, "--revision", "1"]
      Mix.Tasks.Vxpipe.Flow.Publish.run(read)
      assert_receive {:mix_shell, :info, [published]}
      assert JSON.decode!(published)["published"]
      Mix.Tasks.Vxpipe.Flow.Show.run(read)
      assert_receive {:mix_shell, :info, [shown]}
      assert JSON.decode!(shown)["flow_definition"] == definition
    end

    selected =
      put_in(
        live,
        ["defaults", "capabilities", "speech_to_text"],
        source()["defaults"]["capabilities"]["speech_to_text"]
      )

    File.write!(path, JSON.encode!(selected))
    Save.run(args ++ ["--file", path])
    assert_receive {:mix_shell, :info, [saved]}
    assert %{"flow_id" => id, "validation_errors" => []} = JSON.decode!(saved)

    assert {:ok, _old} =
             FlowStore.publish_revision(
               Repo,
               tenant,
               id,
               1,
               ~U[2026-01-01 00:00:00.000000Z],
               :legacy
             )

    read = args ++ ["--flow-id", id, "--revision", "1"]
    Mix.Tasks.Vxpipe.Flow.Publish.run(read)
    assert_receive {:mix_shell, :info, [published]}
    assert JSON.decode!(published)["published"]

    assert {:ok,
            %{publication: %{version: 2, transcript_sources: %{"caller" => "human_stt"}}} =
              adopted} =
             FlowStore.fetch_published_revision(Repo, tenant, id)

    Mix.Tasks.Vxpipe.Flow.Publish.run(read)
    assert_receive {:mix_shell, :info, [^published]}
    assert {:ok, ^adopted} = FlowStore.fetch_published_revision(Repo, tenant, id)
    Mix.Tasks.Vxpipe.Flow.Show.run(read)
    assert_receive {:mix_shell, :info, [shown]}
    assert JSON.decode!(shown)["flow_definition"] == selected
  end

  defp source do
    %{
      "schema_version" => "20261128.01",
      "incoming_call" => %{"caller" => "caller", "handled_by" => "assistant"},
      "defaults" => %{
        "model_type" => "llm",
        "capabilities" => %{
          "speech_to_text" => %{"provider" => "morse_code", "model" => "morse"},
          "llm" => %{"provider" => "fixture", "model" => "test"},
          "text_to_speech" => %{"provider" => "morse_code", "model" => "morse"}
        }
      },
      "participants" => %{
        "caller" => %{
          "type" => "human",
          "connection" => %{"service" => "web", "mode" => "receive", "admission" => "start_call"}
        },
        "assistant" => %{"type" => "agent", "prompt" => String.duplicate("Help. ", 20)}
      }
    }
  end
end
