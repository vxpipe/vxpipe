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
    exercise("morse_code", "morse")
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

  defp published(provider, model, fetch, scenario \\ :clock) do
    {:ok, keyring} = CredentialKeyring.new("test", %{"test" => :crypto.strong_rand_bytes(32)})

    credentials = [
      inspection_repository: {Vxpipe.Persistence.InspectionStore, Repo},
      artifact_repository: {Vxpipe.Persistence.ArtifactStore, Repo},
      usage_repository: {Vxpipe.Persistence.UsageStore, Repo},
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

    {:ok, draft} = Calls.save_flow(tenant.key, source(provider, model, scenario), options)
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

  defp exercise(provider, model, scenario \\ :clock) do
    c = published(provider, model, &System.fetch_env!/1, scenario)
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

  defp speak({peer, track, encoder}, pcm, sequence) do
    # Keep sending silence long enough for server-side turn detection, including before barge-in.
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
      yielded_at: nil,
      input: expected == :welcome,
      spoken: false,
      done: false,
      audible_at: nil,
      loud: 0
    }

    observe(peer, channel, decoder, evidence, System.monotonic_time(:millisecond) + 30_000)
  end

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

          loud =
            for <<s::little-signed-16 <- pcm>>, abs(s) > 327, reduce: evidence.loud do
              count -> count + 1
            end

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
          String.contains?(heard, ["sound check", "soundcheck", "hear me"])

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
