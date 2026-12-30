defmodule Vxpipe.CallEngine.Integration.FishAudioLive3Test do
  use ExUnit.Case, async: false
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.Event.{AgentTurnCompleted, ParticipantTranscription, TextOutput}
  alias Vxpipe.CallEngine.Media.{AudioFrame, PCMResampler}
  alias Vxpipe.CallEngine.Provider.MorseCode.{Config, Encoder}

  alias Vxpipe.CallEngine.{
    TestAudioOutputSink,
    TestCallStartup,
    TestFishLiveRoom,
    TestTransferConnection
  }

  alias Vxpipe.CallEngine.TestFishLiveWire, as: Wire

  @moduletag :capture_log
  @moduletag timeout: 45_000
  @track %{track_id: "microphone", codec: :linear16, sample_rate: 16_000, channels: 1}
  @fixture Path.expand("../fixtures/gpt_live/greeting_24k_mono_s16le.pcm", __DIR__)
  @morse %{provider: "morse_code", model: "morse", options: %{unit_duration_ms: 20}}

  setup do
    TestFishLiveRoom.install_model()
  end

  @tag :integration
  test "independent Morse audio triggers one Live 3 reply before any Fish turn" do
    {ctx, wire} = start(:morse, :fixture)
    speak(ctx, :morse)
    answer_once(:morse)
    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "reply_id" => id} = first}, 2_000
    refute Map.has_key?(first, "for")
    assert_receive {:live_sent, ^wire, %{"reply_id" => ^id, "last" => true} = last}, 2_000
    refute Map.has_key?(last, "for")
    Wire.deliver(wire, %{"type" => "reply.started", "reply_id" => id, "at_ms" => 400})
    pcm = :binary.copy(<<200, 0>>, 480)
    Wire.deliver(wire, %{"type" => "audio", "data" => Msgpax.Bin.new(pcm)})

    Wire.deliver(wire, %{
      "type" => "reply.done",
      "status" => "completed",
      "reply_id" => id,
      "heard_text" => "Hello there.",
      "basis" => "aligned",
      "audio_end_ms" => 420
    })

    verify_playback(ctx)
    refute_received {:test_agent_runtime_stream, _, _}
  end

  for {lane, tag} <- [morse: :live_fish_independent, native: :live_fish_native] do
    @tag :live_providers
    @tag :live_fish_audio
    @tag tag
    test "hosted Live 3 speaks once using the #{lane} caller commit" do
      {ctx, nil} = start(unquote(lane), :hosted)
      speak(ctx, unquote(lane))
      answer_once(unquote(lane))
      verify_playback(ctx)
    end
  end

  defp start(lane, mode) do
    caller = if lane == :morse, do: %{speech_to_text: @morse}, else: %{}

    plan =
      TestFishLiveRoom.plan(%{mode: "wait_for_input"}, caller, :plain,
        transcript_policy: :selected
      )

    assert plan.transcript_sources.caller == if(lane == :morse, do: :human_stt, else: :sts)
    sink = start_supervised!({TestAudioOutputSink, observer: self()})
    options = [credential_source: {__MODULE__, {mode, self()}}]
    assert {:ok, room} = TestCallStartup.start_call(plan, options)

    assert {:ok, attachment} =
             TestCallStartup.attach_caller(plan, room, sink,
               input_track: @track,
               connection_id: "live-input"
             )

    [{authority, _}] = Registry.lookup(CallEngine.RoomRegistry, {plan.tenant_id, plan.room_id})
    wire = if mode == :fixture, do: install_fixture(authority)
    id = plan.room_id
    assert_receive {:test_call_ready, ^id}, 15_000
    TestCallStartup.discard_setup_audio(sink)
    connection = :sys.get_state(authority).connections["live-input"]

    {%{
       command: connection.attach_command,
       attachment: attachment,
       caller: connection.participant_id,
       sink: sink
     }, wire}
  end

  @behaviour CallEngine.CredentialSource
  @impl true
  def resolve({mode, observer}, tenant, "fish_audio" = provider, "default" = name) do
    key = if mode == :fixture, do: "fixture", else: System.fetch_env!("FISHAUDIO_API_KEY")
    bindings = %{{tenant, provider, name} => %{"api_key" => key}}
    source = if mode == :fixture, do: {:await, observer, bindings}, else: {observer, bindings}
    CallEngine.TestTenantCredentialSource.resolve(source, tenant, provider, name)
  end

  defp install_fixture(authority) do
    TestCallStartup.install_sts_fixture(authority,
      wire_module: Wire,
      wire_options: [observer: self()]
    )

    assert_receive {:live_wire, wire}, 2_000
    assert_receive {:live_sent, ^wire, %{"type" => "session.start"}}, 2_000
    Wire.ready(wire)
    wire
  end

  defp speak(ctx, lane) do
    pcm = sample(lane) <> :binary.copy(<<0, 0>>, 16_000)
    assert byte_size(pcm) <= 6 * 32_000
    start = System.monotonic_time(:millisecond)
    frames = for <<part::binary-size(640) <- pcm>>, do: part

    for {part, n} <- Enum.with_index(frames) do
      # Pace the socket in real time. In the Morse case, both inputs
      # receive the same microphone samples.
      receive do
      after
        max(start + 20 * n - System.monotonic_time(:millisecond), 0) -> :ok
      end

      frame = frame(ctx.command, part, n)

      assert :ok =
               TestTransferConnection.run(ctx.command, fn ->
                 if lane == :morse,
                   do: assert(:ok == CallEngine.push_audio(ctx.attachment, frame))

                 CallEngine.push_speech_to_speech_audio(ctx.attachment, frame)
               end)
    end
  end

  defp sample(:morse) do
    {:ok, config} = Config.new(unit_duration_ms: 20)
    {:ok, pcm} = Encoder.encode(config, "HI")
    pcm
  end

  defp sample(:native) do
    {pcm, _} = PCMResampler.resample(File.read!(@fixture), 0, 24_000, 16_000)
    pcm
  end

  defp frame(command, part, n) do
    identity =
      Map.take(command, [:tenant_id, :room_id, :incarnation_id, :participant_id, :connection_id])

    struct!(
      AudioFrame,
      Map.merge(
        identity,
        Map.merge(@track, %{
          sequence_number: n,
          timestamp: 320 * n,
          payload: part,
          received_at: System.monotonic_time(:millisecond)
        })
      )
    )
  end

  defp answer_once(lane) do
    assert_receive {:vxpipe_event, %ParticipantTranscription{final: true, text: text}}, 8_000
    assert String.trim(text) != ""
    if lane == :morse, do: assert(text == "HI")
    assert_receive {:test_agent_runtime_stream, model, request}, 3_000
    assert JSON.decode!(List.last(request.messages).content)["message"] == text
    TestFishLiveRoom.answer(model, "Hello there.")
  end

  defp verify_playback(%{sink: sink, caller: caller}) do
    deadline = System.monotonic_time(:millisecond) + 15_000
    assert_receive {:test_audio_output, ^sink, %{audio_scope: :conversation} = first}, 15_000
    assert :ok = TestAudioOutputSink.playback_started(sink)
    assert playback(sink, first, 0, deadline, false)
    assert_receive {:vxpipe_event, %TextOutput{text: "Hello there."}}, 5_000
    assert_receive {:vxpipe_event, %AgentTurnCompleted{}}, 5_000
    refute_received {:test_agent_runtime_stream, _, _}

    refute_received {:vxpipe_event,
                     %ParticipantTranscription{participant_id: ^caller, final: true}}
  end

  defp playback(sink, frame, samples, deadline, audible?) do
    assert frame.sample_rate == @track.sample_rate
    assert frame.channels == 1
    turn = frame.correlation_id
    samples = samples + div(byte_size(frame.payload), 2)
    played = div(samples * 1_000, frame.sample_rate)
    audible? = audible? or frame.payload != :binary.copy(<<0>>, byte_size(frame.payload))
    assert :ok = TestAudioOutputSink.playback_progress(sink, played, played)

    receive do
      {:test_audio_output, ^sink, %{correlation_id: ^turn} = next} ->
        playback(sink, next, samples, deadline, audible?)

      {:test_audio_output_finish, ^sink, ^turn} ->
        assert :ok = TestAudioOutputSink.playback_completed(sink)
        audible?
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        flunk("No complete Live 3 playout")
    end
  end
end
