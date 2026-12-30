defmodule Vxpipe.CallEngine.Speech.DiagnosticSubscriptionTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Diagnostics.CaptureHandoff
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, Channel, DiagnosticSubscription, Event, Session}
  alias Vxpipe.CallEngine.{SpeechDeferredSTT, SpeechSessionProbe, TestCallSettings}

  setup do
    TestCallSettings.start!(__MODULE__)
    {:ok, handoff} = CaptureHandoff.new(self(), settings: TestCallSettings.get(__MODULE__))
    %{handoff: handoff}
  end

  def diagnostic_subscription?(_descriptor), do: flunk("undeclared callback invoked")

  test "a matching function alone cannot subscribe, and the contract applies only to STT" do
    {:ok, descriptor} = SpeechSessionProbe.configure(sample_rate: 24_000)
    refute DiagnosticSubscription.supported?(__MODULE__, descriptor)
    refute DiagnosticSubscription.supported?(SpeechSessionProbe, %{descriptor | kind: :tts})
    refute DiagnosticSubscription.supported?(SpeechSessionProbe, %{descriptor | kind: :sts})
  end

  test "a recognizer opts in per descriptor and receives only current acknowledged requests", %{
    handoff: handoff
  } do
    {session, ready} = start_session(SpeechSessionProbe, 24_000)
    generation = session.generation
    canonical = make_ref()
    channel = GenServer.whereis(Channel.address(session))
    provider = Session.provider(session)
    request_both(session, handoff, canonical)
    assert :ok = Session.ack(session, ready)
    send(channel, {:diagnostic_observer_request, make_ref(), self(), handoff})
    send(channel, {:diagnostic_profile_request, generation, provider, handoff, canonical})
    send(channel, {:diagnostic_profile_request, generation, self(), handoff, :invalid})
    request_both(session, handoff, canonical)
    barrier(session)
    assert_received {:probe_diagnostic, {:diagnostic_observer, ^generation, ^handoff, ^channel}}

    assert_received {:probe_diagnostic,
                     {:diagnostic_profile, ^generation, ^canonical, ^handoff, ^channel}}

    CaptureHandoff.close(handoff)
    request_both(session, handoff, canonical)
    barrier(session)
    refute_received {:probe_diagnostic, _}
    refute_received {:vxpipe_diagnostic_capture, _, _, _, _}
  end

  for provider <- [SpeechSessionProbe, SpeechDeferredSTT] do
    test "an unsupported profile on #{inspect(provider)} never receives the handoff", %{
      handoff: handoff
    } do
      {session, ready} = start_session(unquote(provider), 16_000)
      generation = session.generation
      canonical = make_ref()
      assert :ok = Session.ack(session, ready)
      request_both(session, handoff, canonical)
      barrier(session)

      assert_received {:vxpipe_diagnostic_capture, _, _,
                       {:provider_profile, ^canonical, ^generation, :unsupported}, _}

      refute_received {:probe_diagnostic, _}
      assert :ok = Session.push_audio(session, <<0, 0>>)
    end
  end

  defp start_session(provider, rate) do
    tree = start_supervised!({CapabilityTree, owner: self()})

    {:ok, session, :starting} =
      Session.start(CapabilityTree.scope(tree),
        provider: provider,
        options: [sample_rate: rate],
        private: [observer: self(), input_result: :ok]
      )

    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :ready} = ready}, 1_000
    {session, ready}
  end

  defp request_both(session, handoff, canonical) do
    assert :ok = DiagnosticSubscription.request(session, handoff)
    assert :ok = DiagnosticSubscription.request_profile(session, handoff, canonical)
  end

  defp barrier(session) do
    _ = :sys.get_state(Channel.address(session))
    _ = :sys.get_state(Session.provider(session))
  end
end
