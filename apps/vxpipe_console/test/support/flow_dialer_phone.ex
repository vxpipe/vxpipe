defmodule Vxpipe.Console.Test.FlowDialerPhone do
  @moduledoc false
  import ExUnit.Callbacks
  import ExUnit.Assertions
  import Vxpipe.Console.Test.FlowDialer

  alias Vxpipe.CallEngine.{
    OpeningAudio.AssetCache,
    OpeningAudio.Download,
    TestOpeningAudioFetcher
  }

  alias Vxpipe.Console.Test.ManagedPhoneCall
  alias Vxpipe.Gateway.{CallAdmission, Dialer, TelnyxFixture, TestTelephonySocket}
  alias Vxpipe.Gateway.Telephony.{LegSupervisor, OutgoingLeg}
  alias Vxpipe.Persistence.{CredentialKeyring, Repo}
  alias Vxpipe.Providers.Telnyx.{ClientState, TelephonyMediaSocket}

  @sound "https://example.invalid/dialer-phone.wav"

  def configure(ctx, settings \\ []) do
    {:ok, keyring} = CredentialKeyring.new("editor", %{"editor" => :crypto.strong_rand_bytes(32)})

    ctx =
      ctx
      |> Map.put(:context, repo: Repo, keyring: keyring)
      |> ManagedPhoneCall.configure(Keyword.take(settings, [:carrier_mode]))

    {CallAdmission, runtime} = ctx.phone_endpoint.router.call_admission.backend

    legs = start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: __MODULE__.Legs})

    runtime =
      Keyword.update!(runtime, :outbound_leg_connector, fn {connector, opts} ->
        {connector, Keyword.put(opts, :leg_supervisor, legs)}
      end)

    inventory = fn _, %{search: n} ->
      numbers = if n == "+15550001000", do: [%{number: n}], else: []
      {:ok, %{numbers: numbers, next_page: nil}}
    end

    ctx = %{ctx | options: Keyword.put(runtime, :number_reader, inventory)}
    cache = start_supervised!({AssetCache, maximum_entries: 8, maximum_bytes: 8_388_608})
    path = Application.app_dir(:vxpipe_call_engine, "priv/audio/wait_sounds/connection-cue.wav")

    result =
      if settings[:fail?],
        do: {:error, :download_failed},
        else: {:ok, %Download{body: File.read!(path), content_type: "audio/wav"}}

    fetcher = {TestOpeningAudioFetcher, [observer: self(), response: result]}
    opts = Keyword.put(ctx.options, :wait_sound_settings, cache: cache, fetcher: fetcher)
    %{ctx | options: opts}
  end

  def begin_call(ctx) do
    %{run: run} = ready(ctx)
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
    refute_received {:test_telephony_dial, _}
    join_caller(client, channel, answer)
    await(ctx, run.id, :connected)
    %{client: client, channel: channel, run: run}
  end

  def dial(ctx) do
    call = begin_call(ctx)
    {dial, leg} = ringing()
    Map.merge(call, %{dial: dial, leg: leg})
  end

  def ringing do
    assert_receive {:test_telephony_dial, dial}, 6_000
    assert {:ok, leg} = LegSupervisor.lookup_outgoing(dial.leg_id)
    assert :ok = OutgoingLeg.await(leg, 2_000)
    {dial, leg}
  end

  def open_phone(ctx, run, dial) do
    socket =
      start_supervised!(
        Supervisor.child_spec({TestTelephonySocket, observer: self()}, restart: :temporary)
      )

    assert {:ok, binding, _} =
             TestTelephonySocket.open(socket, TelephonyMediaSocket, fn ->
               TelnyxFixture.open_media(ctx.phone_endpoint, dial.media_url, %{
                 "call_control_id" => "outbound-call-control",
                 "call_session_id" => "outbound-call-session",
                 "client_state" => ClientState.encode(dial.leg_id),
                 "from" => dial.from,
                 "to" => dial.to,
                 "stream_id" => "editor-outbound"
               })
             end)

    assert binding.call_id == run.run_id
    assert binding.incarnation_id == run.incarnation_id
    socket
  end

  def event(kind, fields \\ []) do
    struct!(
      Vxpipe.CallEngine.Telephony.Event,
      Keyword.merge(
        [
          kind: kind,
          provider: :telnyx,
          provider_event_id: "event-#{kind}",
          provider_connection_id: "voice-application-harness",
          provider_call_control_id: "outbound-call-control",
          provider_call_leg_id: "outbound-call-leg",
          provider_call_session_id: "outbound-call-session",
          occurred_at: DateTime.utc_now(),
          occurred_at_provenance: :provider_reported
        ],
        fields
      )
    )
  end

  def direct do
    source()
    |> Map.put(:incoming_call, %{caller: "visitor", handled_by: "desk", phone_handler: %{}})
    |> Map.put(:wait_sounds, %{call_setup: @sound})
    |> update_in([:participants], &Map.delete(&1, "agent"))
    |> put_in([:participants, "desk"], %{
      type: "human",
      connection: %{
        service: "saved-phone",
        mode: "dial",
        number: "+15550001001",
        caller_id: %{type: "number", number: "+15550001000"}
      }
    })
  end
end
