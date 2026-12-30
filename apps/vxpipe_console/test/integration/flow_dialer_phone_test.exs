defmodule Vxpipe.Console.Integration.FlowDialerPhoneTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer

  alias Vxpipe.CallEngine.{
    TestOpeningAudioFetcher,
    OpeningAudio.AssetCache,
    OpeningAudio.Download
  }

  alias Vxpipe.Console.Test.ManagedPhoneCall
  alias Vxpipe.Gateway.{CallAdmission, Dialer}
  alias Vxpipe.Gateway.Telephony.{LegSupervisor, MediaAdmission, OutgoingLeg}
  alias Vxpipe.Persistence.{CredentialKeyring, Repo}
  alias Vxpipe.Persistence.Schema.{Call, DialerTransfer}

  @moduletag :integration
  @moduletag capture_log: true
  @sound "https://example.invalid/dialer-phone.wav"

  setup do
    ctx = setup_editor()
    {:ok, keyring} = CredentialKeyring.new("editor", %{"editor" => :crypto.strong_rand_bytes(32)})
    ctx = ManagedPhoneCall.configure(Map.put(ctx, :context, repo: Repo, keyring: keyring))
    {CallAdmission, runtime} = ctx.phone_endpoint.router.call_admission.backend

    inventory = fn _, %{search: n} ->
      {:ok, %{numbers: [%{number: n}], next_page: nil}}
    end

    ctx = %{ctx | options: Keyword.put(runtime, :number_reader, inventory)}
    cache = start_supervised!({AssetCache, maximum_entries: 8, maximum_bytes: 8_388_608})
    path = Application.app_dir(:vxpipe_call_engine, "priv/audio/wait_sounds/connection-cue.wav")
    result = {:ok, %Download{body: File.read!(path), content_type: "audio/wav"}}
    fetcher = {TestOpeningAudioFetcher, [observer: self(), response: result]}
    opts = Keyword.put(ctx.options, :wait_sound_settings, cache: cache, fetcher: fetcher)
    %{ctx | options: opts} |> saved(direct())
  end

  test "a cold URL waits for admission and a direct phone call waits for usable caller media",
       ctx do
    {:ok, pending} = Dialer.prepare(ctx.scope, ctx.options)
    {:ok, _} = Dialer.stop(ctx.scope, pending.id, :cancelled, ctx.options)
    refute_received {:test_opening_audio_fetch, _, _}
    refute_received {:test_telephony_dial, _}

    %{run: run} = ready(ctx)
    assert_received {:test_opening_audio_fetch, @sound, _}
    refute_received {:test_opening_audio_fetch, _, _}
    refute_received {:test_telephony_dial, _}
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
    refute_received {:test_telephony_dial, _}
    join_caller(client, channel, answer)
    await(ctx, run.id, :connected)
    assert_receive {:test_telephony_dial, dial}, 3_000
    assert dial.from == "+15550001000"
    assert dial.to == "+15550001001"
    assert dial.limits.answered < 3600
    assert {:ok, leg} = LegSupervisor.lookup_outgoing(dial.leg_id)
    on_exit(fn -> LegSupervisor.stop_outgoing(dial.leg_id) end)
    assert :ok = OutgoingLeg.await(leg, 2_000)
    assert Repo.get!(DialerTransfer, dial.leg_id).run_id == run.run_id
    refute Repo.exists?(Call)
    {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
    assert_receive {:test_telephony_end_leg, end_leg}, 2_000
    assert end_leg.leg.leg_id == dial.leg_id
    await(ctx, run.id, :ended)
    assert_revoked(ctx, dial)
    refute_received {:test_telephony_dial, _}
    refute_received {:test_telephony_answer, _}
    refute Repo.exists?(Call)
  end

  test "a stalled leg cannot keep its media reservation when the dialer allows redial", ctx do
    %{run: run} = ready(ctx)
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
    join_caller(client, channel, answer)
    await(ctx, run.id, :connected)
    assert_receive {:test_telephony_dial, dial}, 3_000
    assert {:ok, leg} = LegSupervisor.lookup_outgoing(dial.leg_id)
    on_exit(fn -> LegSupervisor.stop_outgoing(dial.leg_id) end)
    assert :ok = OutgoingLeg.await(leg, 2_000)
    :ok = :sys.suspend(leg)

    try do
      {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
      await(ctx, run.id, :ended, 6_000)
      assert_revoked(ctx, dial)
    after
      :ok = :sys.resume(leg)
    end

    assert_receive {:test_telephony_end_leg, end_leg}, 2_000
    assert end_leg.leg.leg_id == dial.leg_id
    refute_received {:test_telephony_dial, _}
  end

  defp assert_revoked(ctx, dial) do
    token = dial.media_url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()

    result =
      MediaAdmission.consume(ctx.options[:media_admission], ctx.phone_service.ingress_key, token)

    revoked = match?({:error, :invalid_media_token}, result)
    assert revoked, "a previous staff media reservation was usable after the slot was released"
  end

  defp direct do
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
