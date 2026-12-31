defmodule Vxpipe.Console.Integration.ConversationalSpeechTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.TestManagedWebCall
  alias Vxpipe.Console.TestDataRequestFlow, as: Web
  alias Vxpipe.Providers.LiveModels
  alias Vxpipe.Calls
  alias Vxpipe.Calls.{ProviderCredentials, ProviderCredentialSource}
  alias Vxpipe.Persistence.{CredentialKeyring, ProviderCredentialStore, Repo}
  alias ExWebRTC.{PeerConnection, MediaStreamTrack}
  alias Vxpipe.CallEngine.Provider.MorseCode.{Config, Decoder, Encoder}
  alias Membrane.Opus.Encoder.Native, as: OpusEncoder
  alias Membrane.Opus.Decoder.Native, as: OpusDecoder

  alias Vxpipe.Console.Test.FlowDialer, as: Editor
  alias Vxpipe.Gateway.Dialer
  alias Vxpipe.Gateway.MCP.CallTools

  @moduletag :capture_log
  @moduletag timeout: 100_000

  @tag :integration
  @tag :published_audio_only
  test "a published WebRTC call saves both transcripts when the session supplies only audio" do
    ctx = alternate_editor()
    :ok = Vxpipe.CallEngine.Speech.AlternateTwoWay.observe(ctx.tenant)
    mode = {"human_stt", "agent_stt"}
    source = Map.put(mixed_source(), :media_policy, %{save_transcripts: true})

    assert {:ok, saved} = Calls.save_flow(ctx.tenant, source, ctx.options)
    assert saved.validation_errors == []
    assert {:ok, _} = Calls.publish_flow(ctx.tenant, saved.flow_id, saved.revision, ctx.options)
    active = start_call(Map.put(ctx, :spec, saved.flow_id))
    {peer, channel} = connect(active.session_id, chat: true)
    Web.send_rtvi(peer, channel, "client-ready", %{version: "2.1.0"})
    assert_receive {:alternate_setup, provider, wire, _}, 5_000
    send(provider, {:accepted, wire})
    [%{receiver: %{track: %{id: track}}}] = PeerConnection.get_transceivers(peer)

    assert :ok =
             Vxpipe.Gateway.TestRTVIReadiness.assert_ready(peer, channel, track, "client-ready")

    alternate_turn(peer, provider, mode)
    assert {:ok, actor} = Calls.authenticate(ctx.tenant, ctx.secret, :calls, ctx.options)
    caller = active.call.plan.participants["caller"].participant_id
    agent = active.call.plan.participants["assistant"].participant_id
    messages = [{caller, "HI"}, {agent, "OK"}]
    fetch = fn -> public_messages(actor, active.call.id, ctx.options) end

    assert ^messages =
             Editor.wait_until(
               fetch,
               fn entries -> if length(entries) >= 2, do: entries end,
               System.monotonic_time(:millisecond) + 8_000
             )

    Web.finish(ctx, active)
    assert ^messages = fetch.()
  end

  defp public_messages(actor, id, options) do
    alias Vxpipe.Console.{CallInspectionPresenter, CallInspectionQuery, CallsInspectionBackend}

    assert {:ok, details} =
             CallInspectionQuery.run(actor, id, backend: {CallsInspectionBackend, options})

    messages(CallInspectionPresenter.present(details))
  end

  @tag :integration
  @tag :mixed_transcripts
  test "a mixed route reopens with the played model and keeps old inspections on a native switch" do
    alias Vxpipe.Console.{CallInspectionPresenter, CallInspectionQuery, CallsInspectionBackend}

    ctx = alternate_editor()
    {:ok, actor} = Calls.authenticate(ctx.tenant, ctx.secret, :calls, ctx.options)

    mixed = mixed_source()

    assert {:ok, saved} = Calls.save_flow(ctx.tenant, mixed, ctx.options)
    assert saved.validation_errors == []
    id = saved.flow_id
    assert {:ok, %{routes: [route]}} = Calls.publish_flow(ctx.tenant, id, 1, ctx.options)
    assert {:ok, old, _} = Calls.prepare_call(actor, route.key, %{}, ctx.options)
    assert {:ok, reopened} = Calls.fetch_flow(ctx.tenant, id, 1, ctx.options)
    assert reopened.source == saved.source

    native = put_in(mixed, [:defaults, :capabilities, :speech_to_speech, :model], "gemini-live-1")

    assert {:ok, new} =
             Calls.save_flow(ctx.tenant, native, Keyword.put(ctx.options, :flow_id, id))

    assert new.validation_errors == []
    assert {:ok, %{routes: [next]}} = Calls.publish_flow(ctx.tenant, id, 2, ctx.options)
    assert {:error, :route_unavailable} = Calls.prepare_call(actor, route.key, %{}, ctx.options)
    assert {:ok, current, _} = Calls.prepare_call(actor, next.key, %{}, ctx.options)
    assert {:ok, reopened} = Calls.fetch_flow(ctx.tenant, id, 2, ctx.options)
    assert reopened.source == new.source

    for {call, expected, model} <- [
          {old, "agent_stt", "test-audio-only"},
          {current, "sts", "gemini-live-1"}
        ] do
      assert {:ok, details} =
               CallInspectionQuery.run(actor, call.id,
                 backend: {CallsInspectionBackend, ctx.options}
               )

      page = CallInspectionPresenter.present(details)

      agent = inspected_agent(page, call, "assistant")
      specialist = inspected_agent(page, call, "specialist")

      assert agent["transcript_sources"] == %{"caller" => "human_stt", "output" => expected}
      assert specialist["transcript_sources"] == %{"caller" => "human_stt", "output" => "sts"}
      assert Enum.any?(agent["capabilities"], &(&1["model"] == model))

      assert Enum.any?(agent["capabilities"], &(&1["model"] == "morse" and &1["name"] == "STT")) ==
               (expected == "agent_stt")

      refute JSON.encode!(page) =~ "guest-key"
    end

    assert request(
             ctx.secret,
             :post,
             "/api/tenants/#{ctx.tenant}/calls/#{current.id}/join-tokens",
             %{}
           ).status == 201

    args = %{"tenant_key" => ctx.tenant, "call_id" => old.id}
    assert {:ok, valid} = CallTools.authorize(actor, "create_join_token", args)

    assert {:ok, _} =
             CallTools.call(actor, "create_join_token", valid, ctx.options)
  end

  # The audio spells HI and OK. Distinct session text exposes a source mix-up.
  for {model, caller, output, heard, spoken} <- [
        {"test-input-only", "sts", "agent_stt", "Native greeting", "OK"},
        {"test-output-only", "human_stt", "sts", "HI", "Native reply"},
        {"test-audio-only", "human_stt", "agent_stt", "HI", "OK"}
      ] do
    @tag :integration
    @tag :audio_only_draft
    test "a saved #{model} draft fills only missing transcripts over private WebRTC" do
      ctx = alternate_editor()
      :ok = Vxpipe.CallEngine.Speech.AlternateTwoWay.observe(ctx.tenant)
      mode = {unquote(caller), unquote(output)}
      expected = {unquote(heard), unquote(spoken)}
      ctx = Editor.saved(ctx, alternate_source(unquote(model), mode))
      assert {:ok, draft} = Calls.fetch_flow(ctx.tenant, ctx.scope.flow_id, 1, ctx.options)
      assert draft.validation_errors == []
      %{run: run} = Editor.ready(ctx)
      {peer, channel, offer} = Editor.make_offer()
      assert {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
      Editor.join_caller(peer, channel, answer)
      assert_receive {:alternate_setup, provider, wire, _}, 5_000
      send(provider, {:accepted, wire})
      # The private channel must suppress even transfer progress.
      assert_receive {:ex_webrtc, ^peer, {:data, ^channel, payload}}, 8_000
      assert %{"id" => "setup-ready", "type" => "bot-ready"} = JSON.decode!(payload)
      Editor.await(ctx, run.id, :connected)
      alternate_turn(peer, provider, mode)
      assert_private_messages(ctx, run, expected, mode)
      assert_private_only(ctx, run.run_id)
      assert {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
      Editor.await(ctx, run.id, :ended)
      assert_private_messages(ctx, run, expected, mode)
      assert_private_only(ctx, run.run_id)
      # Close synchronously so the peer has delivered its queued data.
      assert :ok = PeerConnection.close(peer)
      refute_received {:ex_webrtc, ^peer, {:data, ^channel, _}}
      refute_received {:test_agent_runtime_stream, _, _}
    end
  end

  defp inspected_agent(page, call, key) do
    id = Map.fetch!(call.plan.participants, key).participant_id

    assert %{"value" => %{"role" => "agent"} = agent} =
             Enum.find(page["participants"], &(&1["id"] == id))

    agent
  end

  defp assert_private_only(ctx, id) do
    assert {:ok, actor} = Calls.authenticate(ctx.tenant, ctx.secret, :calls, ctx.options)
    assert {:ok, %{calls: []}} = Calls.list_calls(actor, ctx.options)
    assert {:error, :not_found} = Calls.fetch_call(ctx.tenant, id, ctx.options)

    assert request(ctx.secret, :post, "/api/tenants/#{ctx.tenant}/calls/#{id}/join-tokens", %{}).status ==
             404

    args = %{"tenant_key" => ctx.tenant, "call_id" => id}
    assert {:ok, valid} = CallTools.authorize(actor, "create_join_token", args)
    assert {:error, :not_found} = CallTools.call(actor, "create_join_token", valid, ctx.options)
  end

  defp speech_options do
    {:ok, keyring} = CredentialKeyring.new("test", %{"test" => :crypto.strong_rand_bytes(32)})

    credentials = [
      inspection_repository: {Vxpipe.Persistence.InspectionStore, Repo},
      artifact_repository: {Vxpipe.Persistence.ArtifactStore, Repo},
      usage_repository: {Vxpipe.Persistence.UsageStore, Repo},
      provider_credential_repository: {ProviderCredentialStore, [repo: Repo, keyring: keyring]}
    ]

    configure(
      Keyword.put(credentials, :credential_source, {ProviderCredentialSource, credentials})
    )
  end

  defp alternate_editor do
    options = speech_options()
    {:ok, tenant, key} = Calls.bootstrap_tenant("Speech fixture", [:calls], options)

    assert {:ok, _} =
             ProviderCredentials.provision(
               tenant.key,
               "google",
               "default",
               "api_key",
               %{"api_key" => "guest-key"},
               options
             )

    Editor.with_editor(%{tenant: tenant.key, secret: key.secret, options: options})
  end

  defp mixed_source do
    alternate_source("test-audio-only", {"human_stt", "agent_stt"})
    |> put_in([:participants, "assistant", :transfers], ["specialist"])
    |> put_in([:participants, "specialist"], %{
      type: "agent",
      prompt: "Help with billing.",
      capabilities: %{speech_to_speech: %{provider: "morse_code", model: "morse"}}
    })
  end

  defp alternate_source(model, {caller, output}) do
    stt = %{provider: "morse_code", model: "morse", options: settings("morse_code")}

    raw =
      put_in(
        source("morse_code", "morse", :clock),
        [:defaults, :capabilities, :speech_to_speech],
        %{provider: "google", model: model}
      )

    raw =
      if caller == "human_stt",
        do: put_in(raw, [:defaults, :capabilities, :speech_to_text], stt),
        else: raw

    if output == "agent_stt",
      do: put_in(raw, [:participants, "assistant", :capabilities], %{speech_to_text: stt}),
      else: raw
  end

  defp alternate_turn(peer, provider, {caller, output}) do
    {task, decoder} = microphone(peer, sample("morse_code", "hi"))
    assert_receive {:alternate_input, ^provider, context, _pcm}, 4_000
    turn = make_ref()
    assert :ok = GenServer.call(provider, {:emit, :speech_started, [turn_ref: turn]})
    assert Task.await(task, 10_000) > 0
    input = if caller == "sts", do: "Native greeting", else: ""

    assert :ok =
             GenServer.call(
               provider,
               {:emit, :turn_ended,
                [turn_ref: turn, text: input, endpointing: :provider_semantic]}
             )

    assert :ok =
             GenServer.call(
               provider,
               {:emit, :response_started,
                [turn_ref: turn, response_index: 1, response_context: context]}
             )

    assert_receive {:sts_output_permitted, ^provider, _, ^turn, request}, 2_000
    {:ok, config} = Config.new(sample_rate: 24_000, unit_duration_ms: 40)
    {:ok, reply} = Encoder.encode(config, "OK")

    for <<frame::binary-size(960) <- reply>> do
      assert {:ok, _} = GenServer.call(provider, {:output, request, frame})
      assert_receive {:vxpipe_speech_credit, _, ^request, _, :ok}, 2_000
    end

    if output == "sts" do
      assert :ok =
               GenServer.call(
                 provider,
                 {:emit, :output_transcript, [turn_ref: turn, text: "Native reply", final: true]}
               )
    end

    assert :ok =
             GenServer.call(
               provider,
               {:emit, :output_completed, [turn_ref: turn, request_ref: request]}
             )

    assert_morse_reply(peer, decoder, "OK")
  end

  @tag :integration
  test "the saved-call probe verifies microphone audio, a spoken response and hangup without a hosted model" do
    exercise("morse_code", "morse")
  end

  @tag :integration
  test "republication changes the caller source in authorized inspections without retargeting the old call" do
    alias Vxpipe.Persistence.FlowStore
    alias Vxpipe.Console.{CallInspectionPresenter, CallInspectionQuery, CallsInspectionBackend}

    c = published("fish_audio", "live-3", fn _ -> "test-key" end)
    {:ok, actor} = Calls.authenticate(c.tenant, c.secret, :calls, c.options)

    source =
      put_in(
        source("fish_audio", "live-3", :clock),
        [:defaults, :capabilities, :speech_to_text],
        %{provider: "morse_code", model: "morse", options: settings("morse_code")}
      )

    mixed =
      source
      |> put_in([:participants, "assistant", :transfers], ["specialist"])
      |> put_in([:participants, "specialist"], %{
        type: "agent",
        prompt: "Help with billing.",
        capabilities: %{speech_to_speech: %{provider: "morse_code", model: "morse"}}
      })

    assert {:ok, saved} = Calls.save_flow(c.tenant, mixed, c.options)

    assert {:ok, %{routes: [route]}} =
             FlowStore.publish_revision(
               Repo,
               c.tenant,
               saved.flow_id,
               1,
               saved.inserted_at,
               :legacy
             )

    assert {:ok, old, _} = Calls.prepare_call(actor, route.key, %{}, c.options)
    assert {:ok, adopted} = Calls.publish_flow(c.tenant, saved.flow_id, 1, c.options)
    assert adopted.publication.version == 2
    assert {:ok, new, _} = Calls.prepare_call(actor, route.key, %{}, c.options)

    for {call, expected} <- [{old, "sts"}, {new, "human_stt"}] do
      assert {:ok, details} =
               CallInspectionQuery.run(actor, call.id,
                 backend: {CallsInspectionBackend, c.options}
               )

      page = CallInspectionPresenter.present(details)
      agents = for %{"value" => %{"role" => "agent"} = v} <- page["participants"], do: v
      [agent, specialist] = agents
      [caller] = for %{"value" => %{"role" => "caller"} = v} <- page["participants"], do: v
      assert agent["transcript_sources"] == %{"caller" => expected, "output" => "sts"}
      assert specialist["transcript_sources"] == %{"caller" => "human_stt", "output" => "sts"}
      assert Enum.any?(specialist["capabilities"], &(&1["model"] == "morse"))
      assert Enum.any?(agent["capabilities"], &(&1["model"] == "live-3"))
      refute Map.has_key?(caller, "transcript_sources")
      assert Enum.any?(caller["capabilities"], &(&1["model"] == "morse"))
      refute JSON.encode!(page) =~ "test-key"
    end
  end

  @tag :integration
  test "a native-only saved draft uses its speech session for both transcripts over WebRTC" do
    ctx = Editor.setup_editor() |> Editor.saved(source("morse_code", "morse", :clock))
    private_turn(ctx, :native)
  end

  @tag :integration
  test "a saved draft uses caller STT over private WebRTC without publication or ordinary call rows" do
    alias Vxpipe.Persistence.Schema.FlowPublication

    source =
      put_in(
        source("morse_code", "morse", :clock),
        [:defaults, :capabilities, :speech_to_text],
        %{provider: "morse_code", model: "morse", options: settings("morse_code")}
      )

    ctx = Editor.setup_editor() |> Editor.saved(source)
    private_turn(ctx, :local)
    refute Repo.get_by(FlowPublication, flow_id: String.to_integer(ctx.scope.flow_id))
  end

  @tag :live_providers
  @tag :live_fish_audio
  @tag :live_web_fish_draft
  test "a private Live 3 draft uses caller STT and leaves its legacy publication intact" do
    alias Vxpipe.Calls.Dialer.Scope
    alias Vxpipe.Persistence.FlowStore

    Vxpipe.CallEngine.TestFishLiveRoom.install_model()
    c = published("fish_audio", "live-3", &System.fetch_env!/1, {:caller, :legacy})
    editor = Editor.with_editor(c)
    assert {:ok, scope} = Scope.new(editor.principal, c.tenant, c.spec, 1, editor.tab)
    assert {:ok, prior} = FlowStore.fetch_published_revision(Repo, c.tenant, c.spec)
    assert prior.publication.version == 1
    assert prior.publication.transcript_policy == nil
    private_turn(Map.put(editor, :scope, scope), :fish)
    assert {:ok, ^prior} = FlowStore.fetch_published_revision(Repo, c.tenant, c.spec)
  end

  for {lane, tag, expected} <- [
        {:legacy, :live_web_fish_legacy, :sts},
        {:morse, :live_web_fish_independent, :human_stt},
        {:native, :live_web_fish_native, :sts}
      ] do
    @tag :integration
    test "a saved Live 3 Flow prepares the #{lane} caller path with only the Fish connection" do
      Vxpipe.CallEngine.TestFishLiveRoom.install_model()

      c =
        published(
          "fish_audio",
          "live-3",
          fn "FISHAUDIO_API_KEY" -> "test" end,
          {:caller, unquote(lane)}
        )

      {:ok, principal} = Calls.authenticate(c.tenant, c.secret, :calls, c.options)
      assert {:ok, prepared, _} = Calls.prepare_call(principal, c.route, %{}, c.options)

      {:ok, startup} =
        Vxpipe.CallEngine.PlanStartup.new(
          prepared.plan,
          Application.fetch_env!(:vxpipe_call_engine, Vxpipe.CallEngine.Application)
          |> Keyword.put(:credential_source, Keyword.fetch!(c.options, :credential_source))
          |> Keyword.put(:owner, self())
        )

      assert startup.speech_to_speech.usage_provider.model == "live-3"

      assert Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources.for_agent(
               prepared.plan,
               "assistant"
             ) ==
               {unquote(expected), :sts}

      assert is_nil(prepared.plan.transcript_sources) == (unquote(lane) == :legacy)
    end

    @tag :live_providers
    @tag :live_fish_audio
    @tag tag
    test "published Live 3 responds once over WebRTC to the #{lane} caller" do
      Vxpipe.CallEngine.TestFishLiveRoom.install_model()
      c = published("fish_audio", "live-3", &System.fetch_env!/1, {:caller, unquote(lane)})
      active = start_call(c)

      assert Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources.for_agent(
               active.call.plan,
               "assistant"
             ) ==
               {unquote(expected), :sts}

      {peer, channel} = Web.ready(active)

      if unquote(lane) == :legacy do
        assert {:ok, %{publication: %{version: 2}}} =
                 Calls.publish_flow(c.tenant, c.spec, 1, c.options)
      end

      pcm = caller_sample(unquote(lane))
      {task, decoder} = microphone(peer, pcm)
      text = answer_live_three(unquote(lane))

      assert %{done: true, input: true, spoken: true} =
               await_turn(peer, channel, decoder, {:caller, unquote(lane), text})

      assert Task.await(task, 10_000) > 0
      Web.finish(c, active)
      refute_received {:test_agent_runtime_stream, _, _}
      alias Vxpipe.Persistence.Schema.{Call, UsageObservation}
      stored = Repo.get_by!(Call, public_id: active.call.id)
      assert stored.state == :ended
      assert {:error, :not_found} = Vxpipe.Gateway.Session.claim(active.session_id)
      usage = Repo.all_by(UsageObservation, call_id: stored.id)

      assert [duration] =
               for(
                 %{
                   capability: :speech_to_speech,
                   outcome: :succeeded,
                   provider: %{"model" => "live-3"},
                   measurement: %{"component" => "egress_audio", "quantity" => ms}
                 } <- usage,
                 ms > 0,
                 do: ms
               )

      assert is_integer(duration)
      refute Enum.any?(usage, &(&1.capability == :text_to_speech))
    end
  end

  for {provider, model, tag} <- LiveModels.conversational_speech() do
    @tag :integration
    test "#{model} prepares the saved WebRTC call with only its required encrypted connections" do
      model = unquote(model)
      c = published(unquote(provider), model, fn _ -> "test-key" end)
      {:ok, principal} = Calls.Administration.authenticate(c.tenant, c.secret, :calls, c.options)
      assert {:ok, prepared, _} = Calls.prepare_call(principal, c.route, %{}, c.options)

      opts =
        Application.fetch_env!(:vxpipe_call_engine, Vxpipe.CallEngine.Application)
        |> Keyword.put(:credential_source, Keyword.fetch!(c.options, :credential_source))
        |> Keyword.put(:owner, self())

      assert :ok = Vxpipe.CallEngine.PlanStartup.validate(prepared.plan, opts)
      assert {:ok, startup} = Vxpipe.CallEngine.PlanStartup.new(prepared.plan, opts)
      assert startup.speech_to_speech.usage_provider.model == model
      assert_displayed_models(c, prepared.id, unquote(provider), model)

      if model == "live-3" do
        assert startup.agent_activation[:usage_provider].model == LiveModels.llm("openai").model
      else
        assert is_nil(startup.agent_activation)
      end
    end

    @tag :live_providers
    @tag :live_conversational_speech
    @tag clock_model: model
    @tag tag
    test "#{model} speaks over WebRTC with its published bindings and calls the clock" do
      exercise(unquote(provider), unquote(model))
    end

    @tag :live_providers
    @tag :live_speech_overlap
    @tag overlap_model: model
    @tag tag
    test "#{model} greets the caller and yields to microphone interruption" do
      exercise(unquote(provider), unquote(model), :overlap)
    end
  end

  @tag :integration
  test "a pre-tool filler or a prior response cannot satisfy the next microphone turn" do
    start = %{"type" => "bot-started-speaking"}
    stop = %{"type" => "bot-stopped-speaking"}

    reply = fn text ->
      %{"type" => "bot-output", "data" => %{"spoken_status" => "completed", "text" => text}}
    end

    tool = %{
      "type" => "llm-function-call-stopped",
      "data" => %{
        "function_name" => "get_current_time",
        "cancelled" => false,
        "result" => %{"timezone" => "UTC", "iso8601" => "2026-01-01T12:00:00Z"}
      }
    }

    evidence = %{
      expected: :clock,
      tool: false,
      started: false,
      input: true,
      spoken: false,
      done: false,
      audible_at: 20,
      loud: 500
    }

    next =
      evidence |> update(start) |> update(reply.("Let me check")) |> update(stop) |> update(tool)

    refute next.spoken
    refute next.started
    refute next.done
    assert next.loud == 0
    assert is_nil(next.audible_at)

    for text <- ["Please check the current time using the clock tool.", "The clock failed"] do
      echoed = next |> update(start) |> update(reply.(text)) |> update(stop)
      refute echoed.spoken
    end

    # Duplex can speak a preamble and the post-tool answer in a single burst.
    active = evidence |> update(start) |> update(tool)
    refute active.spoken
    assert active.loud == 0
    assert is_nil(active.audible_at)
    refute update(active, reply.("I will check the clock.")).spoken
    continued = active |> update(reply.("Let me check. Clock ready.")) |> update(stop)
    assert continued.spoken and continued.done
    refute evidence |> update(start) |> update(reply.("Clock ready.")) |> Map.fetch!(:spoken)

    answered = next |> update(start) |> update(reply.("Clock, READY.")) |> update(stop)
    assert answered.spoken

    follow =
      %{next | expected: :pong} |> update(start) |> update(reply.("Clock ready")) |> update(stop)

    refute follow.spoken
  end

  @tag :integration
  test "the legacy sound check and the independent HI stay distinct after Opus" do
    alias Vxpipe.CallEngine.Media.PCMResampler

    for lane <- [:legacy, :morse] do
      encoder = OpusEncoder.create(48_000, 1, 2_048, 64_000, 3_001)
      decoder = OpusDecoder.create(48_000, 1)

      pcm =
        for frame <- microphone_frames(caller_sample(lane)), into: <<>> do
          {:ok, payload} = OpusEncoder.encode_packet(encoder, frame, 960)
          OpusDecoder.decode_packet(decoder, payload)
        end

      for rate <- [16_000, 48_000] do
        settings = Map.put(settings("morse_code"), :sample_rate, rate)
        {:ok, config} = Config.new(Map.to_list(settings))
        {:ok, receiver} = Decoder.new(config)
        {bytes, 0} = PCMResampler.resample(pcm, 0, 48_000, rate)

        assert loud_samples(bytes) >= 480
        assert {:ok, _, events} = Decoder.push(receiver, bytes)

        if lane == :legacy do
          assert events == []
        else
          assert for({:final, text} <- events, do: text) == ["HI"]
        end
      end
    end
  end

  @tag :integration
  test "each response requires final caller evidence specific to that microphone turn" do
    speech = fn text ->
      %{"type" => "user-transcription", "data" => %{"text" => text, "final" => true}}
    end

    first = %{expected: :clock, input: false}
    second = %{expected: :pong, input: false}
    question = speech.("Please check the current time using the clock tool.")
    check = speech.("This is a sound check. Can you hear me?")
    refute update(first, check).input
    refute update(second, question).input
    refute update(first, put_in(question, ["data", "final"], false)).input
    assert update(first, question).input
    assert update(second, check).input

    for lane <- [:legacy, :native] do
      wrong = %{expected: {:caller, lane, question["data"]["text"]}, input: false}
      right = %{wrong | expected: {:caller, lane, check["data"]["text"]}}
      refute update(wrong, question).input
      refute update(right, speech.("Another sound check.")).input
      assert update(right, check).input
    end
  end

  @tag :integration
  test "interruptions require a yielded counting turn and a fresh audible reply" do
    start = %{"type" => "bot-started-speaking"}
    stop = %{"type" => "bot-stopped-speaking"}

    pong = %{
      "type" => "bot-output",
      "data" => %{"spoken_status" => "completed", "text" => "Pong"}
    }

    waiting = %{
      expected: :barge,
      tool: true,
      started: false,
      input: false,
      done: false,
      loud: 0,
      audible_at: nil,
      spoken: false,
      yielded_at: nil
    }

    refute update(waiting, pong).spoken
    assert_raise ExUnit.AssertionError, fn -> update(%{waiting | expected: :count}, stop) end
    assert_raise ExUnit.AssertionError, fn -> update(waiting, start) end

    assert_raise ExUnit.AssertionError, fn ->
      update(waiting, put_in(pong, ["data", "text"], "twenty-nine, thirty"))
    end

    for boundary <- [stop, %{"type" => "bot-interrupted"}] do
      yielded = update(waiting, boundary)
      assert is_integer(yielded.yielded_at)
      refute update(yielded, pong).spoken

      assert_raise ExUnit.AssertionError, fn ->
        update(yielded, put_in(pong, ["data", "text"], "twenty-nine, thirty"))
      end

      assert_raise ExUnit.AssertionError, fn ->
        yielded
        |> update(start)
        |> update(put_in(pong, ["data", "text"], "Three, four"))
        |> update(stop)
        |> update(start)
        |> update(pong)
      end

      reply = yielded |> update(start) |> update(pong) |> update(stop)
      assert reply.spoken and reply.done
      assert reply.yielded_at == yielded.yielded_at
    end
  end

  @tag :integration
  test "a cancelled or foreign inference observation cannot satisfy the Live 3 binding" do
    binding = %{provider: "openai", model: "gpt-6-luna"}

    usage = %{
      capability: :model_inference,
      outcome: :cancelled,
      provider: %{"name" => binding.provider, "model" => binding.model}
    }

    refute completed_inference?(usage, binding)
    refute completed_inference?(%{usage | outcome: :succeeded}, %{binding | provider: "google"})
    assert completed_inference?(%{usage | outcome: :succeeded}, binding)
  end

  @tag :integration
  test "failed turns and cancelled clocks cannot pass a live probe" do
    for event <- [
          %{"type" => "error-response"},
          %{
            "type" => "llm-function-call-stopped",
            "data" => %{
              "function_name" => "get_current_time",
              "cancelled" => false,
              "result" => %{}
            }
          },
          %{
            "type" => "llm-function-call-stopped",
            "data" => %{"function_name" => "get_current_time", "cancelled" => true}
          }
        ] do
      assert_raise ExUnit.AssertionError, fn -> update(%{}, event) end
    end
  end

  defp private_turn(ctx, scenario) do
    %{run: run} = Editor.ready(ctx)
    {peer, channel, offer} = Editor.make_offer()
    assert {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
    Editor.connect(peer, channel, answer)
    Editor.await(ctx, run.id, :connected)
    {task, decoder} = microphone(peer, sample("morse_code", "hi"))

    reply =
      case scenario do
        mode when mode in [:local, :native] ->
          "RECEIVED HI"

        :fish ->
          answer_live_three(:morse)
          "Hello there."
      end

    if scenario == :fish do
      assert %{loud: loud} = await_turn(peer, channel, decoder, :private)
      assert loud >= 480
    else
      assert_morse_reply(peer, decoder, reply)
    end

    assert Task.await(task, 10_000) > 0
    assert_private_messages(ctx, run, {"HI", reply}, scenario)
    assert {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
    Editor.await(ctx, run.id, :ended)
    assert_private_messages(ctx, run, {"HI", reply}, scenario)
    refute_received {:ex_webrtc, ^peer, {:data, ^channel, _}}
    refute_received {:test_agent_runtime_stream, _, _}
    refute Repo.get_by(Vxpipe.Persistence.Schema.Call, public_id: run.run_id)
  end

  defp assert_morse_reply(peer, decoder, reply) do
    options = Map.put(settings("morse_code"), :sample_rate, 48_000)
    assert {:ok, config} = Config.new(Map.to_list(options))
    assert {:ok, receiver} = Decoder.new(config)
    deadline = System.monotonic_time(:millisecond) + 10_000
    assert receive_morse_reply(peer, decoder, receiver, deadline) == reply
  end

  defp receive_morse_reply(peer, decoder, receiver, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining <= 0, do: flunk("Morse reply did not finish in time")

    receive do
      {:ex_webrtc, ^peer, {:rtp, _, _, packet}} ->
        pcm = OpusDecoder.decode_packet(decoder, packet.payload)

        # Ignore the connection cue until the first Morse tone.
        if receiver.current_kind == nil and not Vxpipe.Gateway.TestAudioTone.tone?(pcm, 700) do
          receive_morse_reply(peer, decoder, receiver, deadline)
        else
          assert {:ok, next, events} = Decoder.push(receiver, pcm)

          case for({:final, text} <- events, do: text) do
            [] -> receive_morse_reply(peer, decoder, next, deadline)
            [text] -> text
          end
        end
    after
      remaining ->
        assert {:ok, _, [{:final, text}]} = Decoder.flush(receiver)
        text
    end
  end

  defp assert_private_messages(ctx, run, {heard, reply}, scenario) do
    panel =
      Editor.wait_until(
        fn ->
          assert {:ok, observation} = Dialer.observe(ctx.scope, run.id, nil, ctx.options)
          Vxpipe.Console.FlowDialerJSON.render(observation).snapshot
        end,
        fn panel ->
          if Enum.count(panel["timeline"], &(&1["kind"] == "message")) >= 2, do: panel
        end,
        System.monotonic_time(:millisecond) + 10_000
      )

    [agent] = for %{"value" => %{"role" => "agent"} = v} <- panel["participants"], do: v
    [caller] = for %{"value" => %{"role" => "caller"} = v} <- panel["participants"], do: v

    {input, output} =
      case scenario do
        :native -> {"sts", "sts"}
        mode when mode in [:local, :fish] -> {"human_stt", "sts"}
        {_, _} = mode -> mode
      end

    assert agent["transcript_sources"] == %{"caller" => input, "output" => output}

    if input == "sts" do
      assert caller["capabilities"] == []
    else
      assert Enum.any?(caller["capabilities"], &(&1["model"] == "morse"))
    end

    assert messages(panel) == [{caller["id"], heard}, {agent["id"], reply}]
  end

  defp messages(view) do
    for %{"kind" => "message", "value" => v} <- view["timeline"],
        do: {v["participant_id"], v["text"]}
  end

  defp microphone(peer, pcm) do
    [%{sender: sender}] = PeerConnection.get_transceivers(peer)
    track = MediaStreamTrack.new(:audio)
    :ok = PeerConnection.replace_track(peer, sender.id, track)
    encoder = OpusEncoder.create(48_000, 1, 2_048, 64_000, 3_001)
    decoder = OpusDecoder.create(48_000, 1)
    supervisor = start_supervised!(Task.Supervisor)
    task = Task.Supervisor.async(supervisor, fn -> speak({peer, track, encoder}, pcm, 0) end)
    {task, decoder}
  end

  defp answer_live_three(lane) do
    assert_receive {:test_agent_runtime_stream, model, input}, 16_000
    assert %{origin: :caller} = caller = List.last(input.messages)
    text = JSON.decode!(caller.content)["message"]
    assert String.trim(text) != ""

    if lane == :morse,
      do: assert(text == "HI"),
      else: assert(sound_check?(String.downcase(text)))

    Vxpipe.CallEngine.TestFishLiveRoom.answer(model, "Hello there.")
    text
  end

  defp published(provider, model, fetch, scenario \\ :clock) do
    options = speech_options()
    {:ok, tenant, key} = Calls.bootstrap_tenant("Speech probe", [:calls], options)

    keys =
      case scenario do
        {:caller, _} -> [{"fish_audio", "FISHAUDIO_API_KEY"}]
        _ -> required_keys(provider, model)
      end

    for {name, env} <- keys do
      payload = %{"api_key" => fetch.(env)}

      case ProviderCredentials.provision(tenant.key, name, "default", "api_key", payload, options) do
        {:ok, _} -> :ok
        _ -> flunk("unable to configure the #{name} test connection")
      end
    end

    {:ok, draft} = Calls.save_flow(tenant.key, source(provider, model, scenario), options)
    assert draft.validation_errors == []

    publication =
      if scenario == {:caller, :legacy} do
        Vxpipe.Persistence.FlowStore.publish_revision(
          Repo,
          tenant.key,
          draft.flow_id,
          draft.revision,
          DateTime.utc_now(),
          :legacy
        )
      else
        Calls.publish_flow(tenant.key, draft.flow_id, draft.revision, options)
      end

    assert {:ok, %{routes: [route]}} = publication

    %{
      tenant: tenant.key,
      spec: draft.flow_id,
      secret: key.secret,
      options: options,
      route: route.key
    }
  end

  defp exercise(provider, model, scenario \\ :clock) do
    c = published(provider, model, &System.fetch_env!/1, scenario)
    active = start_call(c)
    agent = Map.fetch!(active.call.plan.participants, "assistant")
    assert agent.capabilities.speech_to_speech.model == model

    if provider == "morse_code" do
      assert %{caller: :sts, outputs: %{"assistant" => :sts}} =
               active.call.plan.transcript_sources

      assert is_nil(
               Map.fetch!(active.call.plan.participants, "caller").capabilities.speech_to_text
             )
    end

    if model == "live-3" do
      assert agent.capabilities.llm.model == LiveModels.llm("openai").model
    else
      assert is_nil(agent.capabilities.llm)
    end

    {peer, channel} = Web.ready(active)
    [%{sender: sender}] = PeerConnection.get_transceivers(peer)
    track = MediaStreamTrack.new(:audio)
    :ok = PeerConnection.replace_track(peer, sender.id, track)
    encoder = OpusEncoder.create(48_000, 1, 2_048, 64_000, 3_001)
    decoder = OpusDecoder.create(48_000, 1)
    mic = {peer, track, encoder}
    supervisor = start_supervised!({Task.Supervisor, []})

    exchange = fn name, sequence, expected ->
      pcm = if expected == :welcome, do: <<>>, else: sample(provider, name)
      start = System.monotonic_time(:millisecond)
      send_audio = Task.Supervisor.async(supervisor, fn -> speak(mic, pcm, sequence) end)

      %{audible_at: audible_at, yielded_at: yielded_at} =
        await_turn(peer, channel, decoder, expected)

      if expected == :barge do
        assert is_integer(yielded_at) and (yielded_at - start) in 100..7500
        IO.puts("WebRTC #{model} yielded after #{yielded_at - start} ms")
      end

      assert is_integer(audible_at) and audible_at >= start
      next = Task.await(send_audio, 10_000)
      IO.puts("WebRTC #{model} #{expected} microphone to audible reply #{audible_at - start} ms")
      next
    end

    case scenario do
      :clock ->
        seq = exchange.("clock", 0, if(provider == "morse_code", do: :local, else: :clock))
        if provider != "morse_code", do: exchange.("sound", seq, :pong)

      :overlap ->
        first = exchange.(nil, 0, :welcome)
        next = exchange.("count", first, :count)
        exchange.("stop", next, :barge)
    end

    Web.finish(c, active)
    alias Vxpipe.Persistence.Schema.{Call, UsageObservation}
    stored = Repo.get_by!(Call, public_id: active.call.id)
    assert stored.state == :ended
    assert_displayed_models(c, active.call.id, provider, model)
    assert {:error, :not_found} = Vxpipe.Gateway.Session.claim(active.session_id)
    usage = Repo.all_by(UsageObservation, call_id: stored.id)

    speech =
      Enum.filter(
        usage,
        &(&1.capability == :speech_to_speech and &1.measurement["component"] == "egress_audio")
      )

    assert speech != []
    label = if model == "morse", do: "morse_code", else: model
    assert Enum.uniq(Enum.map(speech, & &1.provider["model"])) == [label]

    audible =
      for %{outcome: :succeeded, measurement: %{"quantity" => ms}} <- speech,
          is_integer(ms) and ms > 0,
          do: ms

    assert length(audible) >= if(provider == "morse_code", do: 1, else: 2)
    IO.puts("WebRTC #{model} completed egress #{Enum.sum(audible)} ms")

    if model == "live-3" do
      assert Enum.any?(usage, &completed_inference?(&1, agent.capabilities.llm))

      refute Enum.any?(usage, &(&1.capability == :text_to_speech))
    end
  end

  defp assert_displayed_models(c, id, provider, model) do
    alias Vxpipe.Console.{CallInspectionPresenter, CallInspectionQuery, CallsInspectionBackend}

    {:ok, principal} = Calls.Administration.authenticate(c.tenant, c.secret, :calls, c.options)

    assert {:ok, details} =
             CallInspectionQuery.run(principal, id, backend: {CallsInspectionBackend, c.options})

    page = CallInspectionPresenter.present(details)
    [agent] = for %{"value" => %{"role" => "agent"} = value} <- page["participants"], do: value
    speech = %{"name" => "STS", "provider" => provider, "model" => model}

    if model == "live-3" do
      llm = %{"name" => "LLM", "provider" => "openai", "model" => LiveModels.llm("openai").model}
      assert agent["capabilities"] == [llm, speech]
    else
      assert agent["capabilities"] == [speech]
    end
  end

  defp completed_inference?(usage, binding) do
    usage.capability == :model_inference and usage.outcome == :succeeded and
      usage.provider["name"] == binding.provider and usage.provider["model"] == binding.model
  end

  defp required_keys("morse_code", _), do: []

  defp required_keys("fish_audio", "live-3"),
    do: [{"fish_audio", "FISHAUDIO_API_KEY"}, {"openai", "OPENAI_API_KEY"}]

  defp required_keys("fish_audio", _), do: [{"fish_audio", "FISHAUDIO_API_KEY"}]
  defp required_keys(provider, _), do: [{provider, LiveModels.llm(provider).env}]

  defp source("fish_audio", "live-3", {:caller, lane}) do
    base =
      source("fish_audio", "live-3", :clock)
      |> put_in([:defaults, :capabilities, :llm], %{provider: "fixture", model: "echo"})
      |> put_in([:participants, "assistant", :prompt], "Help the caller.")
      |> put_in([:participants, "assistant", :tools], %{})

    if lane in [:morse, :legacy] do
      put_in(base, [:defaults, :capabilities, :speech_to_text], %{
        provider: "morse_code",
        model: "morse",
        options: settings("morse_code")
      })
    else
      base
    end
  end

  defp source(provider, model, :overlap) do
    prompt = """
    This is an English audio equipment test. Greet the caller with exactly "Welcome to the sound test."
    On a counting request, count out loud from one to thirty in a continuous stream of English number
    words with no long pauses. Do not speak any introduction or commentary.
    The sound check response is exactly one word: "Pong". If interrupted, stop counting immediately,
    listen to the entire request, then give only that response. Do not acknowledge or resume the count.
    """

    source(provider, model, :clock)
    |> update_in([:participants, "assistant"], fn agent ->
      %{
        agent
        | prompt: prompt,
          first_message: %{mode: "fixed", text: "Welcome to the sound test."},
          tools: %{}
      }
    end)
  end

  defp source(provider, model, :clock) do
    speech = %{provider: provider, model: model, options: settings(provider)}

    capabilities =
      if model == "live-3" do
        %{
          speech_to_speech: speech,
          llm: %{provider: "openai", model: LiveModels.llm("openai").model}
        }
      else
        %{speech_to_speech: speech}
      end

    tools =
      if provider == "morse_code",
        do: %{},
        else: %{"get_current_time" => %{type: "platform", tool: "get_current_time"}}

    %{
      schema_version: Vxpipe.CallEngine.Flow.schema_version(),
      name: "Conversational speech",
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      defaults: %{model_type: "speech_to_speech", capabilities: capabilities},
      wait_sounds: nil,
      tool_visibility: "full",
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "assistant" => %{
          type: "agent",
          prompt: probe_prompt(provider),
          first_message: %{mode: "wait_for_input"},
          tools: tools,
          transfers: []
        }
      }
    }
  end

  defp probe_prompt("openai") do
    """
    Wait for the caller. Speak only English. This is a two-turn audio equipment test.
    Use exactly two short answers. First answer: "Clock ready". Second answer: "Pong".
    For the first turn you MUST delegate the clock request to the backend and wait for the result.
    The backend MUST call get_current_time exactly once. Never say a time, number, date or timestamp.
    Once the tool succeeds, say exactly "Clock ready". When the caller asks if you can hear them
    for the sound check, just say "Pong". Do not use any tools on the second turn. Do not speak filler.
    """
  end

  defp probe_prompt(_) do
    """
    Wait for the caller. You have a function named get_current_time.
    The caller needs a live clock reading. You do not know the time.
    For a clock question, invoke get_current_time exactly once and wait for its result before you answer.
    Once you have the timestamp, say only Clock ready.
    For the caller's next sound check, answer only Pong without calling any tool again.
    Never announce the time itself.
    """
  end

  defp settings("morse_code"),
    do: %{
      unit_duration_ms: 40,
      window_duration_ms: 20,
      detection_threshold: 2400,
      frequency_tolerance_hz: 250
    }

  defp settings(_), do: %{}

  defp caller_sample(:morse), do: sample("morse_code", "hi")

  # Both paths hear the same microphone. Keep speech below the Morse detector's
  # threshold so the historical publication can use Fish's own transcription.
  defp caller_sample(:legacy) do
    for <<v::little-signed-16 <- caller_sample(:native)>>,
      into: <<>>,
      do: <<div(v, 8)::little-signed-16>>
  end

  defp caller_sample(:native), do: sample("fish_audio", "sound")

  defp sample("morse_code", _) do
    {:ok, config} = Config.new(sample_rate: 48_000, unit_duration_ms: 40)
    {:ok, pcm} = Encoder.encode(config, "HI")
    pcm
  end

  defp sample(_, name) do
    path =
      Path.expand(
        "../fixtures/conversational_speech/#{name}_24k_mono_s16le.pcm",
        __DIR__
      )

    {pcm, 0} = Vxpipe.CallEngine.Media.PCMResampler.resample(File.read!(path), 0, 24_000, 48_000)
    pcm
  end

  defp microphone_frames(pcm) do
    # Keep sending silence long enough for server-side turn detection, including before barge-in.
    for <<chunk::binary-size(1920) <- pcm <> :binary.copy(<<0>>, 144_000)>>, do: chunk
  end

  defp speak({peer, track, encoder}, pcm, sequence) do
    frames = microphone_frames(pcm)

    start = System.monotonic_time(:millisecond)

    for {frame, index} <- Enum.with_index(frames) do
      {:ok, payload} = OpusEncoder.encode_packet(encoder, frame, 960)
      n = sequence + index

      packet =
        ExRTP.Packet.new(payload,
          payload_type: 111,
          sequence_number: n,
          timestamp: n * 960,
          ssrc: 123
        )

      receive do
      after
        max(start + index * 20 - System.monotonic_time(:millisecond), 0) -> :ok
      end

      :ok = PeerConnection.send_rtp(peer, track.id, packet)
    end

    sequence + length(frames)
  end

  defp loud_samples(pcm) do
    for <<s::little-signed-16 <- pcm>>, abs(s) > 327, reduce: 0 do
      count -> count + 1
    end
  end

  defp await_turn(peer, channel, decoder, expected) do
    evidence = %{
      expected: expected,
      tool: expected != :clock,
      started: false,
      yielded_at: nil,
      input: expected == :welcome,
      spoken: false,
      done: false,
      audible_at: nil,
      loud: 0
    }

    observe(peer, channel, decoder, evidence, System.monotonic_time(:millisecond) + 30_000)
  end

  # Private rooms expose audio here. Transcript evidence is only available to
  # the editor through the authorized inspection.
  defp observe(_, _, _, %{expected: :private, loud: loud} = e, _) when loud >= 480, do: e

  defp observe(
         _,
         _,
         _,
         %{expected: :count, input: true, started: true, done: false, audible_at: at} = e,
         _
       )
       when is_integer(at), do: e

  defp observe(
         _,
         _,
         _,
         %{tool: true, input: true, spoken: true, done: true, loud: n, audible_at: at} = e,
         _
       )
       when n >= 480 and is_integer(at), do: e

  defp observe(peer, channel, decoder, evidence, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining <= 0, do: flunk("missing WebRTC evidence #{inspect(evidence)}")

    next =
      receive do
        {:ex_webrtc, ^peer, {:rtp, _, _, packet}} ->
          pcm = OpusDecoder.decode_packet(decoder, packet.payload)

          loud = evidence.loud + loud_samples(pcm)

          at =
            if evidence.started and loud >= 480,
              do: evidence.audible_at || System.monotonic_time(:millisecond)

          %{evidence | loud: loud, audible_at: at}

        {:ex_webrtc, ^peer, {:data, ^channel, raw}} ->
          update(evidence, JSON.decode!(raw))
      after
        remaining -> flunk("missing WebRTC evidence #{inspect(evidence)}")
      end

    observe(peer, channel, decoder, next, deadline)
  end

  defp sound_check?(heard), do: String.contains?(heard, ["sound check", "soundcheck", "hear me"])

  defp update(%{expected: :private}, _), do: flunk("unexpected private RTVI event")

  defp update(_, %{"type" => type}) when type in ["error", "error-response"],
    do: flunk("RTVI reported a call error")

  defp update(e, %{"type" => "user-transcription", "data" => %{"final" => true, "text" => text}})
       when is_binary(text) and text != "" do
    heard = String.downcase(text)

    match? =
      case e.expected do
        :clock ->
          String.contains?(heard, ["clock", "time"])

        :welcome ->
          false

        :count ->
          String.contains?(heard, ["count", "thirty", "30"])

        expected when expected in [:pong, :barge] ->
          sound_check?(heard)

        {:caller, :morse, expected} ->
          text == expected and text == "HI"

        {:caller, lane, expected} when lane in [:native, :legacy] ->
          text == expected and sound_check?(heard)

        :local ->
          true
      end

    %{e | input: e.input or match?}
  end

  defp update(%{expected: :count}, %{"type" => type})
       when type in ["bot-interrupted", "bot-stopped-speaking"],
       do: flunk("count stopped before interruption")

  defp update(%{expected: :barge, yielded_at: nil} = e, %{"type" => type})
       when type in ["bot-interrupted", "bot-stopped-speaking"],
       do: %{e | yielded_at: System.monotonic_time(:millisecond)}

  defp update(%{expected: :barge, yielded_at: nil}, %{"type" => "bot-started-speaking"}),
    do: flunk("replacement audio preceded interruption")

  defp update(%{expected: expected} = e, %{
         "type" => "bot-output",
         "data" => %{"spoken_status" => "completed", "text" => text}
       })
       when expected in [:count, :barge] do
    refute Regex.match?(~r/\b(thirty|30)\b/iu, text), "count ran to completion"

    if expected == :barge and e.started do
      assert Regex.match?(~r/\A[\s\p{P}]*pong[\s\p{P}]*\z/iu, text),
             "unexpected post-interruption speech"

      %{e | spoken: true}
    else
      e
    end
  end

  defp update(e, %{"type" => "bot-started-speaking"}),
    do: %{e | started: true, spoken: false, done: false, loud: 0, audible_at: nil}

  defp update(e, %{"type" => "bot-interrupted"}),
    do: %{e | started: false, spoken: false, done: false, loud: 0, audible_at: nil}

  defp update(e, %{
         "type" => "bot-output",
         "data" => %{"spoken_status" => "completed", "text" => text}
       })
       when is_binary(text) and text != "" do
    marker =
      case e.expected do
        {:caller, _, _} -> ~r/\A[\s\p{P}]*hello there[\s\p{P}]*\z/iu
        :local -> ~r/\breceived\b/iu
        :clock -> ~r/\bclock[\s\p{P}]+ready\b/iu
        :welcome -> ~r/\bwelcome to the sound test\b/iu
        :pong -> ~r/\bpong\b/iu
      end

    %{e | spoken: e.spoken or (e.tool and e.started and Regex.match?(marker, text))}
  end

  defp update(e, %{"type" => "bot-stopped-speaking"}), do: %{e | done: e.started}

  defp update(e, %{
         "type" => "llm-function-call-stopped",
         "data" => %{
           "function_name" => "get_current_time",
           "cancelled" => false,
           "result" => %{"timezone" => zone, "iso8601" => time} = result
         }
       })
       when is_binary(zone) and is_binary(time) do
    refute e.tool
    refute Map.has_key?(result, "error")
    assert {:ok, _, _} = DateTime.from_iso8601(time)
    # Preserve only an open burst. Audio and answer evidence must follow the result.
    %{
      e
      | tool: true,
        started: e.started and not e.done,
        spoken: false,
        done: false,
        loud: 0,
        audible_at: nil
    }
  end

  defp update(_, %{
         "type" => "llm-function-call-stopped",
         "data" => %{"function_name" => "get_current_time"}
       }),
       do: flunk("clock call cancelled or missing its result")

  defp update(e, _), do: e
end
