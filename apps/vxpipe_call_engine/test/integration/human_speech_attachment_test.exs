defmodule Vxpipe.CallEngine.Integration.HumanSpeechAttachmentTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine.{
    LiveScribeSocket,
    TestCallStartup,
    TestScribeRoom,
    TestTenantCredentialSource
  }

  alias Vxpipe.CallEngine.Event.ParticipantTranscription
  alias Vxpipe.Providers.Deepgram.LiveFixture
  alias Vxpipe.Providers.ElevenLabs.STTSession

  @moduletag :live_providers
  @moduletag :live_elevenlabs
  @moduletag :capture_log

  @tag :live_human_stt_attachment
  test "rejects a second microphone and transcribes the original caller on one socket" do
    # Read the existing fixture before opening the only paid connection.
    # Scribe needs 1.5 seconds of silence for the commit, followed by an empty partial.
    pcm = File.read!(LiveFixture.short_pcm_path()) <> :binary.copy(<<0>>, 80_000)
    local = %{provider: "morse_code", model: "morse", options: %{sample_rate: 16_000}}
    plan = TestScribeRoom.plan(%{capabilities: %{speech_to_text: local}})

    settings = [
      enabled: true,
      wire_module: LiveScribeSocket,
      wire_options: [observer: self()],
      media_ingress: [
        maximum_frames: 50,
        maximum_bytes: 262_144,
        maximum_age_ms: 2_000,
        maximum_consecutive_overflows: 5
      ]
    ]

    assert {:ok, room} =
             TestCallStartup.start_call(plan,
               credential_source: {__MODULE__, self()},
               speech_runtime: [speech_to_text: [providers: %{STTSession => settings}]]
             )

    caller = TestScribeRoom.attach(plan, room, plan.entry_caller)
    assert_receive {:live_scribe_socket, socket}, 5_000
    monitor = Process.monitor(socket)
    _receiver = TestScribeRoom.attach(plan, room, plan.entry_receiver)
    room_id = plan.room_id
    assert_receive {:test_call_ready, ^room_id}, 15_000

    assert {:error, %{code: :stt_source_already_attached}} =
             TestCallStartup.attach_caller(plan, room, nil)

    stream(plan, room, caller, pcm, 1)
    assert_receive {:vxpipe_event, %ParticipantTranscription{final: true, text: text}}, 15_000
    assert Regex.match?(~r/\byes\b/i, text)
    refute_received {:live_scribe_socket, _}
    refute_received {:DOWN, ^monitor, :process, ^socket, _}
  end

  @behaviour Vxpipe.CallEngine.CredentialSource
  @impl true
  def resolve(observer, tenant, "elevenlabs" = provider, "default" = name) do
    bindings = %{
      {tenant, provider, name} => %{"api_key" => System.fetch_env!("ELEVENLABS_API_KEY")}
    }

    TestTenantCredentialSource.resolve({observer, bindings}, tenant, provider, name)
  end

  defp stream(_, _, _, "", _), do: :ok

  defp stream(plan, room, caller, pcm, sequence) do
    size = min(byte_size(pcm), 3200)
    <<chunk::binary-size(^size), rest::binary>> = pcm
    TestScribeRoom.push(plan, room, caller, sequence, chunk)
    tick = make_ref()
    Process.send_after(self(), tick, div(size, 32))
    assert_receive ^tick, 1_000
    stream(plan, room, caller, rest, sequence + 1)
  end
end
