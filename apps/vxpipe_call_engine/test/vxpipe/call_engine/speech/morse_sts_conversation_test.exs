defmodule Vxpipe.CallEngine.Speech.MorseSTSConversationTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Provider.MorseCode.{Config, Encoder}
  alias Vxpipe.CallEngine.Provider.MorseCodeSTS.Session, as: MorseSTS
  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, Session}

  test "only an engine data event starts a private reply without any caller transcript" do
    session = start_session(provider: MorseSTS, owner: self())
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}
    assert :ok = Session.ack(session, ready)
    input = Vxpipe.CallEngine.TestNativeDataRequest.response()
    {:ok, caller} = Vxpipe.AgentRuntime.Input.participant("caller", input.content, :listener)
    assert {:error, :invalid_platform_event} = Session.platform_event(session, caller)

    assert {:error, :invalid_platform_event} =
             Session.platform_event(session, %{input | content: "speak this"})

    assert :ok = Session.push_audio(session, :binary.copy(<<0, 0>>, 321))
    assert :ok = Session.platform_event(session, input)

    assert_receive {:vxpipe_speech,
                    %Event{session: ^session, kind: :input_submitted, request_ref: ref} =
                      submitted}

    assert :ok = Session.ack(session, submitted)

    assert_receive {:vxpipe_speech,
                    %Event{session: ^session, kind: :platform_started, request_ref: ^ref} =
                      started}

    assert :ok = Session.ack(session, started)
    assert {:ok, _output} = Session.admit_output(session, started.turn_ref)

    assert_receive {:vxpipe_speech,
                    %Event{session: ^session, kind: :output_transcript, text: "DATA READY"}}

    refute_received {:vxpipe_speech, %Event{kind: :turn_ended}}
    refute_received {:vxpipe_speech, %Event{kind: :input_transcript}}
  end

  test "a committed negative result, an unknown outcome and a delivery error remain distinct" do
    alias Vxpipe.AgentRuntime.Input
    alias Vxpipe.CallEngine.Speech.PlatformEvent
    input = Vxpipe.CallEngine.TestNativeDataRequest.response()
    data = JSON.decode!(input.content)["data"]

    for {changes, expected} <- [
          {Map.delete(data, "success"), "UPDATED"},
          {%{data | "success" => false}, "REJECTED"}
        ] do
      {:ok, host} = Input.platform(:call_variables_updated, changes, :listener)
      assert {:ok, event} = PlatformEvent.new(host)
      assert PlatformEvent.local_reply(event) == expected
    end

    for {status, expected} <- [
          {"timeout", "TIMEOUT"},
          {"delivery_failed", "FAILED"},
          {"invalidated", "INVALID"},
          {"retry", "RETRY"}
        ] do
      info =
        Map.merge(Map.take(data, ["request_id", "event_id"]), %{
          "outcome" => status,
          "retries_remaining" => 0,
          "retry_eligible" => false
        })

      {:ok, host} = Input.platform(:data_request_status, info, :listener)
      assert {:ok, event} = PlatformEvent.new(host)
      assert PlatformEvent.local_reply(event) == expected
    end
  end

  test "a second local host shares the codec without requesting credentials or changing the installed offering" do
    alias Vxpipe.CallEngine.{SpeechToSpeechRuntime, TestTenantCredentialSource}
    alias Vxpipe.CallEngine.Flow.CapabilitySelection
    alias Vxpipe.CallEngine.PlanStartup.SpeechToSpeechActivation
    alias Vxpipe.CallEngine.Speech.{AlternateTwoWay.Tones, LocalBinding, Offering, Offerings}

    assert {:ok, [guest]} = Tones.offerings()
    assert {:ok, installed} = Offerings.resolve(:sts, "morse_code", "morse")
    assert {:error, _} = Offerings.resolve(:sts, "guest", "morse")
    assert guest.model == installed.model and guest.variant == installed.variant
    assert {:error, _} = Tones.configure(sample_rate: 48_000)
    assert {:error, _} = Tones.configure(turn_control: "hybrid")
    assert {:ok, _} = installed.session.configure(sample_rate: 48_000, turn_control: "hybrid")

    selection = %CapabilitySelection{
      provider: "guest",
      model: "morse",
      kind: :speech_to_speech,
      credential_name: nil,
      options: %{},
      provider_options: %{}
    }

    options = [credential_source: {TestTenantCredentialSource, {self(), %{}}}]
    assert {:error, _} = Offering.selection_options(installed, selection)

    assert {:error, _} =
             LocalBinding.resolve(guest, %{selection | credential_name: "default"}, options)

    refute_received {:tenant_credential_resolved, _, _, _}
    resolved = LocalBinding.resolve(guest, selection, options)
    refute_received {:tenant_credential_resolved, _, _, _}
    assert {:ok, {Tones, []} = selected, []} = resolved

    activation = %SpeechToSpeechActivation{system_prompt: "guest", tools: []}
    assert {:ok, ^selected, private} = SpeechToSpeechRuntime.provider(selected, [], activation)

    assert {:ok, [name: "guest", model: "morse"]} =
             SpeechToSpeechRuntime.usage_identity(Tones, [])

    assert {:ok, descriptor} = Tones.configure([])
    assert {:error, _} = LocalBinding.fetch([installed], descriptor)
    assert {:ok, ^guest} = LocalBinding.fetch([installed, guest], descriptor)

    session = start_session(provider: Tones, owner: self(), private: private)
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}
    assert :ok = Session.ack(session, ready)
    provider = Session.provider(session)
    monitor = Process.monitor(provider)
    first = exchange(session, "HI")
    refute first == exchange(session, "OK")
    assert :ok = Session.close(session)
    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1_000
  end

  test "a single Morse session delivers and settles two independent exchanges" do
    session = start_session(provider: MorseSTS, owner: self())
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}
    assert :ok = Session.ack(session, ready)

    first = exchange(session, "HI")
    second = exchange(session, "OK")
    refute first == second
    assert :ok = Session.close(session)
  end

  defp exchange(session, text) do
    {:ok, config} = Config.new([])
    {:ok, pcm} = Encoder.encode(config, text)
    push_chunks(session, pcm)

    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :speech_started} = started}
    assert :ok = Session.ack(session, started)

    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :input_transcript} = input}
    assert :ok = Session.ack(session, input)
    drain_input_transcripts(session)

    assert_receive {:vxpipe_speech,
                    %Event{session: ^session, kind: :turn_ended, text: ^text} = ended}

    assert :ok = Session.ack(session, ended)

    assert {:ok, output} = Session.admit_output(session, ended.turn_ref)

    assert_receive {:vxpipe_speech,
                    %Event{session: ^session, kind: :output_transcript, text: reply} = output_text}

    assert reply == "RECEIVED " <> text
    assert output_text.final == true
    assert :ok = Session.ack(session, output_text)

    assert_receive {:vxpipe_speech_audio, %Audio{session: ^session} = audio}
    assert :ok = Session.validate_audio(session, audio)
    assert :ok = Session.ack_audio(session, audio)

    drain_output_audio(session, output)

    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :output_completed} = done}
    assert :ok = Session.ack(session, done)
    assert :ok = Session.settle_output(session, output, 0)
    ended.turn_ref
  end

  defp start_session(options) do
    scope =
      start_supervised!(Supervisor.child_spec({CapabilityTree, owner: self()}, id: make_ref()))

    {:ok, session, :starting} = Session.start(CapabilityTree.scope(scope), options)

    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready}} = message, 1_000
    send(self(), message)

    session
  end

  defp push_chunks(session, pcm) do
    for <<chunk::binary-size(320) <- pcm>> do
      assert :ok = Session.push_audio(session, chunk)
    end

    remainder = rem(byte_size(pcm), 320)

    if remainder > 0 do
      <<_::binary-size(byte_size(^pcm) - ^remainder), tail::binary>> = pcm
      assert :ok = Session.push_audio(session, tail)
    end
  end

  defp drain_input_transcripts(session) do
    receive do
      {:vxpipe_speech, %Event{session: ^session, kind: :input_transcript} = event} ->
        assert :ok = Session.ack(session, event)
        drain_input_transcripts(session)
    after
      100 -> :ok
    end
  end

  defp drain_output_audio(session, output) do
    receive do
      {:vxpipe_speech_audio, %Audio{session: ^session} = audio} ->
        assert :ok = Session.validate_audio(session, audio)
        assert :ok = Session.ack_audio(session, audio)
        drain_output_audio(session, output)
    after
      100 -> :ok
    end
  end
end
