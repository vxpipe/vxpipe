defmodule Vxpipe.Calls.AudioQualityTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Calls
  alias Vxpipe.Calls.{InstallationOperator, Principal}

  @snapshot %{
    participant_id: "caller",
    leg_id: "leg-a",
    stream_epoch: "audio-a",
    direction: "inbound",
    observation: "local",
    transport: "sip",
    codec: "pcmu",
    clock_rate: 8_000,
    sequence: 1,
    final: false,
    partial: false,
    start_ms: -10_000,
    end_ms: -9_000,
    stale: false,
    expected: 50,
    received: 49,
    missing: 1,
    jitter_ms: 2.0,
    peak_jitter_ms: 4.0,
    underruns: nil,
    missing_audio_ms: nil,
    buffer: nil
  }

  def fetch_audio_quality({owner, result}, tenant, call_id, limit) do
    send(owner, {:read, tenant, call_id, limit})
    {:ok, result}
  end

  setup do
    {:ok, access} = Calls.operator_call_access(InstallationOperator.authority(), "tenant-1")
    %{access: access}
  end

  test "a later leg with an earlier alphabetical ID follows the original speaker", c do
    first = %{live_sample("one") | leg_id: "z", start_ms: -12_000}
    second = %{live_sample("two") | leg_id: "a"}
    observe_once("current", [first, second])

    assert {:ok, %{streams: streams}} =
             Calls.fetch_audio_quality(c.access, "call", live_options([]))

    assert Enum.map(streams, & &1.leg_id) == ["z", "a"]
  end

  test "G722 and PCMU share an RTP clock but retain separate quality reports", c do
    rows =
      for codec <- ["g722", "pcmu"],
          do: %{
            observed_at: DateTime.utc_now(),
            snapshot: %{@snapshot | codec: codec, stream_epoch: codec}
          }

    assert {:ok, %{streams: streams}} =
             Calls.fetch_audio_quality(c.access, "call", options(true, rows))

    assert length(streams) == 2
  end

  test "read access pins the tenant, and old calls have no fabricated streams", c do
    options = options(false, [])

    assert {:error, :invalid_audio_quality_request} =
             Calls.fetch_audio_quality(nil, "call", options)

    assert {:error, :invalid_audio_quality_request} =
             Calls.fetch_audio_quality(c.access, "", options)

    actor = %Principal{tenant_key: "tenant-1", api_key_id: "k", scopes: MapSet.new([:admin])}
    assert {:error, :insufficient_scope} = Calls.fetch_audio_quality(actor, "call", options)
    refute_received {:read, _, _, _}

    assert {:ok, %{call_id: "call", streams: []}} =
             Calls.fetch_audio_quality(
               c.access,
               "call",
               Keyword.put(options, :tenant_key, "other")
             )

    assert_received {:read, "tenant-1", "call", limit}
    assert limit == 129
  end

  test "a legacy repository cannot break ordinary inspection", c do
    assert {:error, :repository_unavailable} =
             Calls.fetch_audio_quality(c.access, "call",
               archive_repository: {Vxpipe.Calls.TestArchiveRepository, nil}
             )
  end

  test "truncating a large call preserves a visible gap", c do
    streams =
      Enum.map(1..129, fn index ->
        %{
          observed_at: DateTime.utc_now(),
          snapshot: %{@snapshot | stream_epoch: "epoch-#{index}"}
        }
      end)

    assert {:ok, report} = Calls.fetch_audio_quality(c.access, "call", options(false, streams))
    assert length(report.streams) == 128
    assert Enum.all?(report.streams, & &1.partial)
  end

  test "a stopped publisher becomes partial and stale but final measurements do not age", c do
    now = DateTime.utc_now()
    earlier = DateTime.add(now, -40)
    active = %{observed_at: now, snapshot: @snapshot}
    lost = %{observed_at: earlier, snapshot: %{@snapshot | stream_epoch: "lost"}}
    final = %{observed_at: earlier, snapshot: %{@snapshot | stream_epoch: "done", final: true}}

    assert {:ok, %{streams: streams}} =
             Calls.fetch_audio_quality(c.access, "call", options(false, [active, lost, final]))

    by_epoch = Map.new(streams, &{&1.stream_epoch, &1})
    assert Map.fetch!(by_epoch, "audio-a") == @snapshot
    assert %{partial: true, stale: true} = Map.fetch!(by_epoch, "lost")
    assert Map.fetch!(by_epoch, "done") == final.snapshot

    assert {:ok, %{streams: [%{partial: true}]}} =
             Calls.fetch_audio_quality(c.access, "call", options(true, [active]))
  end

  test "the reader rejects unknown fields and enums before disclosure", c do
    for invalid <- [
          Map.put(@snapshot, :transcript, "private"),
          %{@snapshot | transport: "private"}
        ] do
      input = options(false, [%{observed_at: DateTime.utc_now(), snapshot: invalid}])
      assert {:error, :invalid_audio_quality} = Calls.fetch_audio_quality(c.access, "call", input)
    end
  end

  test "live measurements replace old checkpoints without hiding gaps or replacing final streams",
       c do
    old = DateTime.add(DateTime.utc_now(), -40)

    saved = [
      @snapshot,
      %{@snapshot | stream_epoch: "gap", partial: true},
      %{@snapshot | stream_epoch: "done", final: true},
      %{@snapshot | stream_epoch: "lost"}
    ]

    samples = Enum.map(["audio-a", "gap", "done", "new"], &live_sample/1)

    observe_once("current", samples)
    rows = Enum.map(saved, &%{observed_at: old, snapshot: &1})

    assert {:ok, %{streams: streams}} =
             Calls.fetch_audio_quality(c.access, "call", live_options(rows))

    assert length(streams) == 5
    by_epoch = Map.new(streams, &{&1.stream_epoch, &1})

    assert %{
             "audio-a" => %{received: 50, stale: false, partial: false},
             "gap" => %{received: 50, partial: true},
             "done" => %{received: 49, final: true},
             "lost" => %{received: 49, stale: true, partial: true},
             "new" => %{received: 50, transport: "sip"}
           } = by_epoch
  end

  test "unverified, foreign or ended calls cannot read a live observer", c do
    observe_once("previous", [])
    observe_once("current", [])

    for opts <- [options(false, []), live_options([], true)] do
      assert {:ok, %{streams: []}} = Calls.fetch_audio_quality(c.access, "call", opts)
    end

    refute_received {:requested, _}
    assert {:ok, %{streams: []}} = Calls.fetch_audio_quality(c.access, "call", live_options([]))
    assert_received {:requested, "current"}
    refute_received {:requested, "previous"}
  end

  test "a stalled observer does not obscure a responsive leg or mark an on-time checkpoint incomplete",
       c do
    saved = %{observed_at: DateTime.add(DateTime.utc_now(), -20), snapshot: @snapshot}
    observe_once("current", :stall)
    observe_once("current", [live_sample("second")])

    assert {:ok, %{streams: streams}} =
             Calls.fetch_audio_quality(c.access, "call", live_options([saved]))

    assert Enum.any?(streams, &(&1.stream_epoch == "second" and not &1.stale))
    assert Enum.any?(streams, &(&1.stream_epoch == "audio-a" and &1.stale and not &1.partial))
  end

  test "leg numbers stay in the same order when the first checkpoints arrive", c do
    samples = for leg <- ["a", "z"], do: %{live_sample("epoch") | leg_id: leg}

    saved =
      for leg <- ["z", "a"] do
        %{
          observed_at: DateTime.utc_now(),
          snapshot: %{@snapshot | stream_epoch: "epoch", leg_id: leg}
        }
      end

    for rows <- [[], saved] do
      observe_once("current", samples)

      assert {:ok, %{streams: streams}} =
               Calls.fetch_audio_quality(c.access, "call", live_options(rows))

      assert Enum.map(streams, & &1.leg_id) == ["a", "z"]
    end

    assert {:ok, %{streams: archived}} =
             Calls.fetch_audio_quality(c.access, "call", live_options(saved, true))

    assert Enum.map(archived, & &1.leg_id) == ["a", "z"]
  end

  test "live streams remain visible at the report limit and preserve truncation", c do
    rows =
      for index <- 1..128 do
        %{
          observed_at: DateTime.utc_now(),
          snapshot: %{@snapshot | stream_epoch: "saved-#{index}", final: true}
        }
      end

    observe_once("current", [live_sample("new")])

    assert {:ok, %{streams: streams}} =
             Calls.fetch_audio_quality(c.access, "call", live_options(rows))

    assert length(streams) == 128
    assert Enum.all?(streams, & &1.partial)
    assert Enum.any?(streams, &(&1.stream_epoch == "new"))
  end

  defp live_sample(epoch) do
    %{
      @snapshot
      | stream_epoch: epoch,
        sequence: 2,
        received: 50,
        missing: 0,
        direction: :inbound,
        observation: :local,
        transport: :sip,
        codec: :pcmu
    }
  end

  defp live_options(rows, ended \\ false) do
    result = %{ended: ended, streams: rows, live_room: {"call", "room", "current"}}
    [archive_repository: {__MODULE__, {self(), result}}]
  end

  defp observe_once(incarnation, samples) do
    owner = self()

    task = fn ->
      :ok =
        :pg.join(
          Vxpipe.CallEngine.AudioQuality.Live,
          {"tenant-1", "call", "room", incarnation},
          self()
        )

      send(owner, {:ready, self()})

      receive do
        {:"$gen_call", from, :audio_quality_snapshot} ->
          send(owner, {:requested, incarnation})

          if samples == :stall do
            receive do
              :release -> :ok
            end
          else
            GenServer.reply(from, samples)
          end
      end
    end

    pid = start_supervised!(Supervisor.child_spec({Task, task}, id: make_ref()))
    assert_receive {:ready, ^pid}
  end

  defp options(ended, streams),
    do: [archive_repository: {__MODULE__, {self(), %{ended: ended, streams: streams}}}]
end
