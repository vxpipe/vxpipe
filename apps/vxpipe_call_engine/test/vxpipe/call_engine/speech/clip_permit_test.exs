defmodule Vxpipe.CallEngine.Speech.ClipPermitTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.ClipTestProvider
  alias Vxpipe.CallEngine.MediaPolicy.{Effective, Snapshot}
  alias Vxpipe.CallEngine.Speech.{ClipGrant, ClipJob, ClipPermit, ClipRecognition}

  setup do
    supervisor = start_supervised!(ClipJob.supervisor_spec())

    snapshot = %Snapshot{
      present_participant_ids: MapSet.new(["caller", "agent"]),
      revision: 3,
      effective: %Effective{
        audio_routes: :unrestricted,
        transcript_routes: :unrestricted,
        record_audio: false,
        save_transcripts: true
      }
    }

    origin = %{
      agent: "agent",
      listener: "caller",
      audio_interval: 3,
      listener_interval: 3,
      transcript_interval: 3
    }

    grant = ClipGrant.new(origin, 140)
    permit = ClipPermit.new(grant, self())
    options = [encoding: :linear16, sample_rate: 16_000]
    {:ok, descriptor} = ClipTestProvider.configure(options)

    {:ok, binding} =
      ClipRecognition.configure(
        ClipTestProvider.offer(),
        {ClipTestProvider, options},
        [observer: self()],
        descriptor.format
      )

    %{jobs: supervisor, policy: snapshot, permit: permit, binding: %{binding | permit: permit}}
  end

  test "retry rechecks the original intervals and only accepted audio advances the counter",
       ctx do
    {job, provider} = start(ctx, <<1, 0>>)
    allow(ctx.policy)
    assert_receive {:clip_command, ^provider, {:audio, <<1, 0>>}, busy}, 1_000
    GenServer.reply(busy, {:error, :busy})
    allow(ctx.policy)
    assert_receive {:clip_command, ^provider, {:audio, <<1, 0>>}, retry}, 1_000
    assert ClipPermit.samples(ctx.permit) == 0
    GenServer.reply(retry, :ok)
    # A new interval after the last accepted sample cannot authorize finish.
    allow(%{ctx.policy | revision: 4})
    assert_receive {:vxpipe_clip, ^job, {:error, _}}, 1_000
    assert ClipPermit.samples(ctx.permit) == 1
    refute_received {:clip_command, ^provider, :finish, _}
  end

  test "revoke between the policy check and its response prevents the first submission", ctx do
    {job, provider} = start(ctx, <<1, 0>>)
    assert_receive {:"$gen_call", from, :snapshot}, 1_000
    ClipPermit.revoke(ctx.permit)
    GenServer.reply(from, ctx.policy)
    assert_receive {:vxpipe_clip, ^job, {:error, _}}, 1_000
    assert ClipPermit.samples(ctx.permit) == 0
    refute_received {:clip_command, ^provider, _, _}
    refute ClipPermit.settle(ctx.permit)
  end

  test "an acknowledgement in flight survives cancellation without authorizing another chunk",
       ctx do
    {job, provider} = start(ctx, :binary.copy(<<0, 0>>, 2_049))
    allow(ctx.policy)
    assert_receive {:clip_command, ^provider, {:audio, pcm}, from}, 1_000
    assert ClipPermit.delivering?(ctx.permit)
    ClipPermit.revoke(ctx.permit)
    GenServer.reply(from, :ok)
    key = ctx.permit.key
    assert_receive {:vxpipe_sts_clip_released, ^key}, 1_000
    refute ClipPermit.delivering?(ctx.permit)
    assert ClipPermit.samples(ctx.permit) == div(byte_size(pcm), 2)
    assert_receive {:vxpipe_clip, ^job, {:error, _}}, 1_000
    refute_received {:clip_command, ^provider, _, _}
  end

  test "a provider window during the first chunk reaches the room after acceptance and finish adds no samples",
       ctx do
    {job, provider} = start(ctx, <<1, 0>>)
    allow(ctx.policy)
    assert_receive {:clip_command, ^provider, {:audio, <<1, 0>>}, accept}, 1_000
    fields = [audio_duration_ms: 21, provider_request_id: "agent-window"]
    assert :ok = GenServer.call(provider, {:emit, :recognition_window, fields})
    assert ClipPermit.samples(ctx.permit) == 0
    GenServer.reply(accept, :ok)
    key = ctx.permit.key
    assert_receive {:vxpipe_sts_clip_window, ^key, _, 21, "agent-window"}, 1_000
    assert ClipPermit.samples(ctx.permit) == 1
    allow(ctx.policy)
    assert_receive {:clip_command, ^provider, :finish, finish}, 1_000
    fields = [turn_ref: make_ref(), text: "One.", endpointing: :provider_gap]
    assert :ok = GenServer.call(provider, {:emit, :turn_ended, fields})
    assert :ok = GenServer.call(provider, {:emit, :input_finished, []})
    GenServer.reply(finish, :ok)
    assert_receive {:vxpipe_clip, ^job, {:ok, "One."}}, 1_000
    assert ClipPermit.samples(ctx.permit) == 1
    assert_receive {:vxpipe_sts_clip_segment, ^key, _, nil, nil}, 1_000
    refute_received {:vxpipe_sts_clip_window, ^key, _, _, _}
    refute_received {:vxpipe_sts_clip_segment, ^key, _, _, _}
    assert ClipPermit.settle(ctx.permit)
    refute ClipPermit.settle(ctx.permit)
    refute ClipPermit.active?(ctx.permit)
  end

  test "a departed listener cannot authorize another chunk in the same interval", ctx do
    {job, provider} = start(ctx, <<1, 0>>)
    allow(%{ctx.policy | present_participant_ids: MapSet.new(["agent"])})
    assert_receive {:vxpipe_clip, ^job, {:error, _}}, 1_000
    refute_received {:clip_command, ^provider, _, _}
    assert ClipPermit.samples(ctx.permit) == 0
  end

  test "the streaming dispatch reference cannot bypass a finite clip's checks", ctx do
    {job, provider, worker, allocation} = prepare(ctx, <<1, 0>>)
    assert_receive {:"$gen_call", original, :snapshot}, 1_000
    channel = Vxpipe.CallEngine.Speech.Channel.address(allocation)
    dispatch = :sys.get_state(channel).input_permit
    command = %{ref: make_ref(), deadline: ctx.permit.grant.deadline}

    Vxpipe.CallEngine.Speech.Input.submit_stt(
      worker,
      dispatch,
      ClipTestProvider,
      provider,
      command,
      <<2, 0>>
    )

    GenServer.reply(original, ctx.policy)
    assert_receive {:clip_command, ^provider, {:audio, <<1, 0>>}, accept}, 1_000
    GenServer.reply(accept, :ok)
    assert_receive message, 1_000
    assert {:"$gen_call", from, :snapshot} = message
    ClipPermit.revoke(ctx.permit)
    GenServer.reply(from, ctx.policy)
    assert_receive {:vxpipe_clip, ^job, {:error, _}}, 1_000
    refute_received {:clip_command, ^provider, _, _}
  end

  test "the room can release an input killed before it acknowledged a chunk", ctx do
    {job, provider, worker, _} = prepare(ctx, <<1, 0>>)
    monitor = Process.monitor(worker)
    allow(ctx.policy)
    assert_receive {:clip_command, ^provider, {:audio, _}, _}, 1_000
    assert ClipPermit.delivering?(ctx.permit)
    ClipPermit.revoke(ctx.permit)
    assert :ok = ClipJob.cancel(ctx.jobs, job)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 1_000
    ClipPermit.input_down(ctx.permit)
    refute ClipPermit.delivering?(ctx.permit)
    assert ClipPermit.samples(ctx.permit) == 0
  end

  defp start(ctx, pcm) do
    {job, provider, _, _} = prepare(ctx, pcm)
    {job, provider}
  end

  defp prepare(ctx, pcm) do
    assert {:ok, job} = ClipJob.start(ctx.jobs, ctx.binding, pcm, ctx.permit.grant.deadline)
    assert_receive {:allocated, provider, allocation}, 1_000
    # Provider-facing session data never carries the room's write authority.
    refute Map.has_key?(allocation, :clip_permit)
    key = ctx.permit.key
    assert_receive {:vxpipe_sts_clip_input, ^key, worker}, 1_000
    assert is_pid(worker)
    {job, provider, worker, allocation}
  end

  defp allow(snapshot) do
    assert_receive {:"$gen_call", from, :snapshot}, 1_000
    GenServer.reply(from, snapshot)
  end
end
