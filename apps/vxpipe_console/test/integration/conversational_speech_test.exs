defmodule Vxpipe.Console.Integration.ConversationalSpeechTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.TestManagedWebCall
  alias Vxpipe.Console.TestDataRequestFlow, as: Web
  alias Vxpipe.Providers.LiveModels
  alias Vxpipe.Calls
  alias Vxpipe.Calls.{ProviderCredentials, ProviderCredentialSource}
  alias Vxpipe.Persistence.{CredentialKeyring, ProviderCredentialStore, Repo}
  alias ExWebRTC.{PeerConnection, MediaStreamTrack}
  alias Vxpipe.CallEngine.Provider.MorseCode.{Config, Encoder}
  alias Membrane.Opus.Encoder.Native, as: OpusEncoder
  alias Membrane.Opus.Decoder.Native, as: OpusDecoder

  @moduletag :capture_log
  @moduletag timeout: 100_000

  @tag :integration
  test "the saved-call probe verifies microphone audio, a spoken response and hangup without a hosted model" do
    exercise("morse", "morse")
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

      if model == "live-3" do
        assert startup.agent_activation[:usage_provider].model == LiveModels.llm("openai").model
      else
        assert is_nil(startup.agent_activation)
      end
    end

    @tag :live_providers
    @tag :live_conversational_speech
    @tag tag
    test "#{model} speaks over WebRTC with its published bindings and calls the clock" do
      exercise(unquote(provider), unquote(model))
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
        "result" => %{"timezone" => "UTC"}
      }
    }

    evidence = %{
      expected: :clock,
      tool: false,
      started: false,
      input: true,
      spoken: false,
      done: false,
      loud: 500
    }

    next =
      evidence |> update(start) |> update(reply.("Let me check")) |> update(stop) |> update(tool)

    refute next.spoken
    refute next.done
    assert next.loud == 0

    follow =
      %{next | expected: :pong} |> update(start) |> update(reply.("Clock ready")) |> update(stop)

    refute follow.spoken
  end

  @tag :integration
  test "failed turns and cancelled clocks cannot pass a live probe" do
    for event <- [
          %{"type" => "error-response"},
          %{
            "type" => "llm-function-call-stopped",
            "data" => %{"function_name" => "get_current_time", "cancelled" => true}
          }
        ] do
      assert_raise ExUnit.AssertionError, fn -> update(%{}, event) end
    end
  end

  defp published(provider, model, fetch) do
    {:ok, keyring} = CredentialKeyring.new("test", %{"test" => :crypto.strong_rand_bytes(32)})

    credentials = [
      provider_credential_repository: {ProviderCredentialStore, [repo: Repo, keyring: keyring]}
    ]

    options =
      configure(
        Keyword.put(credentials, :credential_source, {ProviderCredentialSource, credentials})
      )

    {:ok, tenant, key} = Calls.bootstrap_tenant("Speech probe", [:calls], options)

    for {name, env} <- required_keys(provider, model) do
      payload = %{"api_key" => fetch.(env)}

      case ProviderCredentials.provision(tenant.key, name, "default", "api_key", payload, options) do
        {:ok, _} -> :ok
        _ -> flunk("unable to configure the #{name} test connection")
      end
    end

    {:ok, draft} = Calls.save_flow(tenant.key, source(provider, model), options)
    assert draft.validation_errors == []

    {:ok, %{routes: [route]}} =
      Calls.publish_flow(tenant.key, draft.flow_id, draft.revision, options)

    %{
      tenant: tenant.key,
      spec: draft.flow_id,
      secret: key.secret,
      options: options,
      route: route.key
    }
  end

  defp exercise(provider, model) do
    c = published(provider, model, &System.fetch_env!/1)
    active = start_call(c)
    agent = Map.fetch!(active.call.plan.participants, "assistant")
    assert agent.capabilities.speech_to_speech.model == model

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
    seq = speak(mic, sample(provider, "greeting"), 0)
    await_turn(peer, channel, decoder, if(provider == "morse", do: :local, else: :clock))

    if provider != "morse" do
      speak(mic, sample(provider, "ping"), seq)
      await_turn(peer, channel, decoder, :pong)
    end

    Web.finish(c, active)
  end

  defp required_keys("morse", _), do: []

  defp required_keys("fish_audio", "live-3"),
    do: [{"fish_audio", "FISHAUDIO_API_KEY"}, {"openai", "OPENAI_API_KEY"}]

  defp required_keys("fish_audio", _), do: [{"fish_audio", "FISHAUDIO_API_KEY"}]
  defp required_keys(provider, _), do: [{provider, LiveModels.llm(provider).env}]

  defp source(provider, model) do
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
      if provider == "morse",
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
          prompt:
            "Wait for the caller. On their first utterance, call get_current_time exactly once before speaking. After receiving the result, say exactly Clock ready. On the next utterance say only Pong.",
          first_message: %{mode: "wait_for_input"},
          tools: tools,
          transfers: []
        }
      }
    }
  end

  defp settings("morse"),
    do: %{
      unit_duration_ms: 40,
      window_duration_ms: 20,
      detection_threshold: 2400,
      frequency_tolerance_hz: 250
    }

  defp settings(_), do: %{}

  defp sample("morse", _) do
    {:ok, config} = Config.new(sample_rate: 48_000, unit_duration_ms: 40)
    {:ok, pcm} = Encoder.encode(config, "HI")
    pcm
  end

  defp sample(_, name) do
    path =
      Path.expand(
        "../../../vxpipe_call_engine/test/fixtures/gpt_live/#{name}_24k_mono_s16le.pcm",
        __DIR__
      )

    {pcm, 0} = Vxpipe.CallEngine.Media.PCMResampler.resample(File.read!(path), 0, 24_000, 48_000)
    pcm
  end

  defp speak({peer, track, encoder}, pcm, sequence) do
    frames = for <<chunk::binary-size(1920) <- pcm <> :binary.copy(<<0>>, 144_000)>>, do: chunk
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

  defp await_turn(peer, channel, decoder, expected) do
    evidence = %{
      expected: expected,
      tool: expected != :clock,
      started: false,
      input: false,
      spoken: false,
      done: false,
      loud: 0
    }

    observe(peer, channel, decoder, evidence, System.monotonic_time(:millisecond) + 30_000)
  end

  defp observe(_, _, _, %{tool: true, input: true, spoken: true, done: true, loud: n}, _)
       when n >= 480, do: :ok

  defp observe(peer, channel, decoder, evidence, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining <= 0, do: flunk("missing WebRTC evidence #{inspect(evidence)}")

    next =
      receive do
        {:ex_webrtc, ^peer, {:rtp, _, _, packet}} ->
          pcm = OpusDecoder.decode_packet(decoder, packet.payload)

          loud =
            for <<s::little-signed-16 <- pcm>>, abs(s) > 327, reduce: evidence.loud do
              count -> count + 1
            end

          %{evidence | loud: loud}

        {:ex_webrtc, ^peer, {:data, ^channel, raw}} ->
          update(evidence, JSON.decode!(raw))
      after
        remaining -> flunk("missing WebRTC evidence #{inspect(evidence)}")
      end

    observe(peer, channel, decoder, next, deadline)
  end

  defp update(_, %{"type" => type}) when type in ["error", "error-response"],
    do: flunk("RTVI reported a call error")

  defp update(e, %{"type" => "user-transcription", "data" => %{"final" => true, "text" => text}})
       when is_binary(text) and text != "",
       do: %{
         e
         | input:
             e.input or e.expected != :pong or String.contains?(String.downcase(text), "ping")
       }

  defp update(%{tool: true} = e, %{"type" => "bot-started-speaking"}),
    do: %{e | started: true, spoken: false, done: false, loud: 0}

  defp update(e, %{"type" => "bot-interrupted"}),
    do: %{e | started: false, spoken: false, done: false, loud: 0}

  defp update(e, %{
         "type" => "bot-output",
         "data" => %{"spoken_status" => "completed", "text" => text}
       })
       when is_binary(text) and text != "" do
    marker =
      case e.expected do
        :local -> "received"
        :clock -> "clock"
        :pong -> "pong"
      end

    %{e | spoken: e.spoken or (e.started and String.contains?(String.downcase(text), marker))}
  end

  defp update(e, %{"type" => "bot-stopped-speaking"}), do: %{e | done: e.started}

  defp update(e, %{
         "type" => "llm-function-call-stopped",
         "data" => %{
           "function_name" => "get_current_time",
           "cancelled" => false,
           "result" => result
         }
       }) do
    refute e.tool
    refute is_map(result) and Map.has_key?(result, "error")
    %{e | tool: true, started: false, spoken: false, done: false, loud: 0}
  end

  defp update(_, %{
         "type" => "llm-function-call-stopped",
         "data" => %{"function_name" => "get_current_time"}
       }), do: flunk("clock call cancelled or missing its result")

  defp update(e, _), do: e
end
