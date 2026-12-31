defmodule Vxpipe.CallEngine.Speech.ClipJobTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.ClipTestProvider
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Provider.MorseCode.{Config, Encoder}
  alias Vxpipe.CallEngine.Speech.{ClipJob, ClipRecognition, Offering, Offerings, Session}
  alias Vxpipe.Providers.MorseCode.STTSession

  setup do
    supervisor = start_supervised!(ClipJob.supervisor_spec())
    %{supervisor: supervisor}
  end

  test "a streaming-only binding cannot start an unpaced clip", %{supervisor: supervisor} do
    binding = %{clip_binding() | streaming?: true}
    assert {:error, :invalid_clip} = ClipJob.start(supervisor, binding, <<1, 0>>, deadline())
    refute_received {:allocated, _, _}
  end

  test "a fresh Morse allocation flushes a clipped final segment in speech order", %{
    supervisor: supervisor
  } do
    {:ok, config} = Config.new([])
    {:ok, first} = Encoder.encode(config, "E")
    {:ok, second} = Encoder.encode(config, "T")
    gap = config.end_gap_units * div(config.sample_rate * config.unit_duration_ms, 1_000) * 2
    tail = binary_part(second, 0, byte_size(second) - gap)

    {:ok, selection} =
      CapabilitySelection.new(%{provider: "morse_code", model: "morse"}, :speech_to_text, [
        "selection"
      ])

    {:ok, offer} = Offerings.resolve(:stt, "morse_code", "morse")
    {:ok, options} = Offering.selection_options(offer, selection)
    {:ok, descriptor} = STTSession.configure(options)
    {:ok, binding} = ClipRecognition.bind(selection, {STTSession, options}, [], descriptor.format)
    pcm = first <> tail

    for pcm <- [pcm, pcm <> <<1, 0>>] do
      {:ok, job} = ClipJob.start(supervisor, binding, pcm, deadline())
      monitor = Process.monitor(job)
      assert_receive {:vxpipe_clip, ^job, {:ok, "E T"}}, 2_500
      assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
      refute_received {:vxpipe_clip, ^job, _}
    end
  end

  test "a fast Morse clip applies backpressure before the next audio push", %{
    supervisor: supervisor
  } do
    options = [sample_rate: 8_000, unit_duration_ms: 20]
    {:ok, config} = Config.new(options)
    text = String.duplicate("E", 64)
    {:ok, pcm} = Encoder.encode(config, text)
    {:ok, offer} = Offerings.resolve(:stt, "morse_code", "morse")
    {:ok, descriptor} = STTSession.configure(options)

    {:ok, binding} =
      ClipRecognition.configure(offer, {STTSession, options}, [], descriptor.format)

    {:ok, job} = ClipJob.start(supervisor, binding, pcm, deadline(4_000))
    monitor = Process.monitor(job)
    assert_receive {:vxpipe_clip, ^job, result}, 4_500
    assert {:ok, ^text} = result
    assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
  end

  test "the owner can detect a consumer crash and reuse its slot after shutdown", %{
    supervisor: supervisor
  } do
    {job, provider, allocation} = start_clip(supervisor, <<1, 0>>)
    monitor = Process.monitor(job)
    provider_monitor = Process.monitor(provider)
    {other, _, _} = start_clip(supervisor, <<1, 0>>)
    Process.exit(allocation.consumer, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
    assert_receive {:DOWN, ^provider_monitor, :process, ^provider, _}, 1_000
    refute_received {:vxpipe_clip, ^job, {:ok, _}}
    # The supervisor may still have the EXIT queued when we see DOWN.
    assert ClipJob.cancel(supervisor, job) in [:ok, {:error, :not_found}]
    {next_job, _, _} = start_clip(supervisor, <<1, 0>>)
    assert :ok = ClipJob.cancel(supervisor, next_job)
    assert :ok = ClipJob.cancel(supervisor, other)
  end

  test "only an unaccepted final chunk or finish can be retried", %{supervisor: supervisor} do
    pcm = :binary.copy(<<1, 0>>, 2_049)
    {job, provider, allocation} = start_clip(supervisor, pcm)
    tree = Session.tree(allocation)
    tree_monitor = Process.monitor(tree)
    job_monitor = Process.monitor(job)
    monitor = Process.monitor(provider)
    assert_receive {:clip_command, ^provider, {:audio, first}, accept}, 1_000
    GenServer.reply(accept, :ok)
    assert_receive {:clip_command, ^provider, {:audio, last}, busy}, 1_000
    assert first <> last == pcm
    :ok = final(provider, make_ref(), "prior")
    GenServer.reply(busy, {:error, :busy})
    assert_receive {:clip_command, ^provider, {:audio, ^last}, retry}, 1_000
    refute_received {:clip_command, ^provider, :finish, _}
    GenServer.reply(retry, :ok)
    assert_receive {:clip_command, ^provider, :finish, busy_finish}, 1_000
    GenServer.reply(busy_finish, {:error, :busy})
    assert_receive {:clip_command, ^provider, :finish, finish}, 1_000

    first_ref = make_ref()
    :ok = emit(provider, :transcript, turn_ref: first_ref, text: "partial")
    :ok = final(provider, first_ref, "same")
    :ok = final(provider, first_ref, "same")
    :ok = final(provider, make_ref(), "same")
    :ok = final(provider, make_ref(), "tail")
    :ok = emit(provider, :input_finished)
    assert {:error, _} = emit(provider, :input_finished)
    assert {:error, _} = final(provider, make_ref(), "late")
    refute_received {:vxpipe_clip, ^job, _}
    GenServer.reply(finish, :ok)
    assert_receive {:vxpipe_clip, ^job, {:ok, "prior same same tail"}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1_000
    assert_receive {:DOWN, ^tree_monitor, :process, ^tree, _}, 1_000
    assert_receive {:DOWN, ^job_monitor, :process, ^job, _}, 1_000
    refute_received {:clip_command, ^provider, _, _}
    refute_received {:vxpipe_clip, ^job, _}
  end

  test "a final from a rejected first chunk cannot complete a later retry", %{
    supervisor: supervisor
  } do
    {job, provider, _} = start_clip(supervisor, <<0, 0>>)
    assert_receive {:clip_command, ^provider, {:audio, _}, first}, 1_000
    :ok = final(provider, make_ref(), "not accepted")
    GenServer.reply(first, {:error, :busy})

    receive do
      {:clip_command, ^provider, {:audio, _}, retry} ->
        GenServer.reply(retry, :ok)
        assert_receive {:clip_command, ^provider, :finish, finish}, 1_000
        :ok = emit(provider, :input_finished)
        GenServer.reply(finish, :ok)
        assert_receive {:vxpipe_clip, ^job, result}, 1_000
        assert {:error, _} = result

      {:vxpipe_clip, ^job, result} ->
        assert {:error, _} = result
    after
      1_000 -> flunk("neither rejection nor retry")
    end

    refute_received {:vxpipe_clip, ^job, {:ok, _}}
  end

  test "a synchronous final belongs to the first successfully accepted chunk", %{
    supervisor: supervisor
  } do
    {job, provider, _} = start_clip(supervisor, <<0, 0>>)
    assert_receive {:clip_command, ^provider, {:audio, _}, first}, 1_000
    :ok = final(provider, make_ref(), "accepted")
    GenServer.reply(first, :ok)
    assert_receive {:clip_command, ^provider, :finish, finish}, 1_000
    :ok = emit(provider, :input_finished)
    GenServer.reply(finish, :ok)
    assert_receive {:vxpipe_clip, ^job, {:ok, "accepted"}}, 1_000
  end

  test "a busy finish cannot validate a prematurely emitted marker", %{supervisor: supervisor} do
    {job, provider, finish} = ready_to_finish(supervisor)
    :ok = final(provider, make_ref(), "premature")
    :ok = emit(provider, :input_finished)
    GenServer.reply(finish, {:error, :busy})
    assert_receive {:vxpipe_clip, ^job, {:error, _}}, 1_000
    refute_received {:vxpipe_clip, ^job, {:ok, _}}
    refute_received {:clip_command, ^provider, :finish, _}
  end

  for mode <- [:empty, :partial, :conflict] do
    @mode mode
    test "#{mode} cannot be a final result", %{supervisor: supervisor} do
      {job, provider, finish} = ready_to_finish(supervisor)
      monitor = Process.monitor(job)
      ref = make_ref()

      case @mode do
        :empty ->
          :ok

        :partial ->
          :ok = emit(provider, :transcript, turn_ref: ref, text: "partial")

        :conflict ->
          :ok = final(provider, ref, "one")
          :ok = final(provider, ref, "two")
      end

      :ok = emit(provider, :input_finished)
      GenServer.reply(finish, :ok)
      assert_receive {:vxpipe_clip, ^job, {:error, _}}, 1_000
      assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
      refute_received {:vxpipe_clip, ^job, {:ok, _}}
    end
  end

  test "an accepted finish plus a single turn cannot replace the terminal", %{
    supervisor: supervisor
  } do
    {job, provider, finish} = ready_to_finish(supervisor, deadline(600))
    monitor = Process.monitor(provider)
    :ok = final(provider, make_ref(), "incomplete")
    GenServer.reply(finish, :ok)
    assert_receive {:vxpipe_clip, ^job, {:error, :timeout}}, 1_500
    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1_000
    refute_received {:vxpipe_clip, ^job, {:ok, _}}
  end

  test "a job cannot use completion queued before its handler runs out of time", %{
    supervisor: supervisor
  } do
    {job, provider, allocation} = start_clip(supervisor, <<0, 0>>, deadline(750))
    assert_receive {:clip_command, ^provider, {:audio, _}, send_audio}, 1_000
    GenServer.reply(send_audio, :ok)
    assert_receive {:clip_command, ^provider, :finish, finish}, 1_000
    true = :erlang.suspend_process(allocation.consumer)

    try do
      :ok = final(provider, make_ref(), "late")
      :ok = emit(provider, :input_finished)
      GenServer.reply(finish, :ok)
      timer = Process.send_after(self(), :past_clip_deadline, 800)
      assert_receive :past_clip_deadline, 1_500
      Process.cancel_timer(timer)
    after
      try do
        :erlang.resume_process(allocation.consumer)
      rescue
        ArgumentError -> :ok
      end
    end

    assert_receive {:vxpipe_clip, ^job, {:error, :timeout}}, 1_000
    refute_received {:vxpipe_clip, ^job, {:ok, _}}
  end

  test "a blocked final acknowledgement cannot renew the clip deadline", %{supervisor: supervisor} do
    alias Vxpipe.CallEngine.Speech.Channel
    ends_at = deadline(1_500)
    {job, provider, allocation} = start_clip(supervisor, <<0, 0>>, ends_at)
    assert_receive {:clip_command, ^provider, {:audio, _}, sent}, 1_000
    GenServer.reply(sent, :ok)
    assert_receive {:clip_command, ^provider, :finish, finish}, 1_000
    GenServer.reply(finish, :ok)
    _ = :sys.get_state(allocation.consumer)
    :ok = :sys.suspend(allocation.consumer)
    :ok = final(provider, make_ref(), "late")
    :ok = emit(provider, :input_finished)
    consumer = allocation.consumer
    :erlang.trace(consumer, true, [:send])
    channel = GenServer.whereis(Channel.address(allocation))
    :ok = :sys.suspend(channel)

    try do
      Process.send_after(self(), :resume, ends_at - 500, abs: true)
      assert_receive :resume, 1_800
      :ok = :sys.resume(allocation.consumer)

      assert_receive {:trace, ^consumer, :send,
                      {:"$gen_call", _, {:command, ^allocation, _, {:ack, %{kind: :turn_ended}}}},
                      ^channel},
                     500

      assert_receive {:vxpipe_clip, ^job, {:error, :timeout}}, 1_000
    after
      try do
        :sys.resume(channel)
      catch
        :exit, _ -> :ok
      end
    end
  end

  test "a provider can emit its final and terminal after it acknowledges finish", %{
    supervisor: supervisor
  } do
    {job, provider, allocation} = start_clip(supervisor, <<0, 0>>)
    assert_receive {:clip_command, ^provider, {:audio, _}, sent}, 1_000
    GenServer.reply(sent, :ok)
    assert_receive {:clip_command, ^provider, :finish, finish}, 1_000
    GenServer.reply(finish, :ok)
    _ = :sys.get_state(allocation.consumer)
    refute_received {:vxpipe_clip, ^job, _}
    :ok = final(provider, make_ref(), "late final")
    :ok = emit(provider, :input_finished)
    assert_receive {:vxpipe_clip, ^job, {:ok, "late final"}}, 1_000
  end

  test "the allocated descriptor must match before the first byte leaves", %{
    supervisor: supervisor
  } do
    binding = clip_binding()
    other = %{binding | descriptor: %{binding.descriptor | finite_input?: false}}
    assert {:ok, job} = ClipJob.start(supervisor, other, <<0, 0>>, deadline())
    assert_receive {:vxpipe_clip, ^job, {:error, :descriptor_mismatch}}, 1_000
    refute_received {:clip_command, _, _, _}
  end

  test "a stalled provider cannot accept a late clip even if the worker has not handled the timer",
       %{supervisor: supervisor} do
    {job, provider, _} = start_clip(supervisor, <<0, 0>>, deadline(600))
    assert_receive {:clip_command, ^provider, {:audio, _}, _}, 500
    monitor = Process.monitor(provider)
    assert_receive {:vxpipe_clip, ^job, {:error, :timeout}}, 1_500
    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1_000
    refute_received {:clip_command, ^provider, :finish, _}
  end

  test "a delayed submission keeps the allocated job ID through expiration" do
    alias Vxpipe.CallEngine.Speech.ClipLifetime
    job = self()
    deadline = deadline(500)
    token = make_ref()

    lifetime =
      start_supervised!(
        Supervisor.child_spec({ClipLifetime, {job, self(), token, deadline}}, restart: :temporary)
      )

    monitor = Process.monitor(lifetime)
    :ok = :sys.suspend(lifetime)

    try do
      assert {:ok, ^job} = ClipLifetime.submit(job, clip_binding(), <<0, 0>>, token)
      _ = Process.send_after(self(), :past_admission, deadline + 1, abs: true)
      assert_receive :past_admission, 1_500
    after
      :ok = :sys.resume(lifetime)
    end

    assert_receive {:DOWN, ^monitor, :process, ^lifetime, :normal}, 1_000
    assert_received {:vxpipe_clip, ^job, {:error, :timeout}}
    refute_received {:allocated, _, _}
    refute_received {:vxpipe_clip, ^job, _}
  end

  test "cancelling a suspended job cannot strand the other admission slot", %{
    supervisor: supervisor
  } do
    {job, provider, _} = start_clip(supervisor, <<1, 0>>, deadline(4_000))
    monitor = Process.monitor(provider)
    true = :erlang.suspend_process(job)

    try do
      _ = ClipJob.cancel(supervisor, job)
      assert {:ok, next} = ClipJob.start(supervisor, clip_binding(), <<2, 0>>, deadline(1_200))
      assert_receive {:allocated, _, _}, 1_000
      assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1_000
      assert :ok = ClipJob.cancel(supervisor, next)
    after
      try do
        :erlang.resume_process(job)
      rescue
        ArgumentError -> :ok
      end
    end
  end

  test "a recognizer stuck in initialization cannot retain a speech scope", %{
    supervisor: supervisor
  } do
    binding = clip_binding()
    binding = %{binding | private: [stall_start: true] ++ binding.private}
    assert {:ok, job} = ClipJob.start(supervisor, binding, <<1, 0>>, deadline(900))
    assert_receive {:initializing, provider}, 1_000
    worker = Process.monitor(provider)
    monitor = Process.monitor(job)

    assert_receive {:DOWN, ^worker, :process, ^provider, _}, 2_000
    assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
    refute_received {:vxpipe_clip, ^job, {:ok, _}}
    refute_received {:clip_command, ^provider, _, _}
  end

  test "a scope crash retires the job and provider without restarting", %{supervisor: supervisor} do
    {job, provider, _} = start_clip(supervisor, <<1, 0>>, deadline(4_000))
    monitor = Process.monitor(job)
    worker = Process.monitor(provider)
    scope = GenServer.whereis(Vxpipe.CallEngine.Speech.CapabilityTree.address({job, :clip_scope}))
    Process.exit(scope, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
    assert_receive {:DOWN, ^worker, :process, ^provider, _}, 1_000
    refute_received {:vxpipe_clip, ^job, {:ok, _}}
  end

  test "a provider crash retires only that job", %{supervisor: supervisor} do
    {job, provider, _} = start_clip(supervisor, <<0, 0>>)
    monitor = Process.monitor(job)
    Process.exit(provider, :kill)
    assert_receive {:vxpipe_clip, ^job, {:error, _}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
    refute_received {:vxpipe_clip, ^job, _}
  end

  test "cancel releases stalled jobs, their provider and the two supervisor slots", %{
    supervisor: supervisor
  } do
    {one, provider, allocation} = start_clip(supervisor, <<0, 0>>)
    {two, other_provider, other} = start_clip(supervisor, <<0, 0>>)
    refute allocation.generation == other.generation
    assert {:error, _} = ClipJob.start(supervisor, clip_binding(), <<0, 0>>, deadline())

    for {job, pid} <- [{one, provider}, {two, other_provider}] do
      monitor = Process.monitor(pid)
      assert :ok = ClipJob.cancel(supervisor, job)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 1_000
      refute_received {:vxpipe_clip, ^job, {:ok, _}}
    end

    assert DynamicSupervisor.count_children(supervisor).active == 0
  end

  test "owner loss kills a stalled provider before the input deadline", %{supervisor: supervisor} do
    binding = clip_binding()
    parent = self()

    owner =
      start_supervised!(
        {Task,
         fn ->
           {:ok, job} = ClipJob.start(supervisor, binding, <<1, 0>>, deadline(4_000))
           send(parent, {:owner_job, job})

           receive do
             :done -> :ok
           end
         end}
      )

    assert_receive {:owner_job, job}, 1_000
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, _}, 1_000
    job_monitor = Process.monitor(job)
    provider_monitor = Process.monitor(provider)
    send(owner, :done)
    assert_receive {:DOWN, ^provider_monitor, :process, ^provider, _}, 1_000
    assert_receive {:DOWN, ^job_monitor, :process, ^job, _}, 1_000
  end

  test "a burst above the event budget cannot produce a truncated success", %{
    supervisor: supervisor
  } do
    {job, provider, _finish} = ready_to_finish(supervisor)
    monitor = Process.monitor(job)

    result =
      Enum.reduce_while(1..64, :ok, fn _, :ok ->
        case burst_final(provider) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)

    assert {:error, _} = result
    assert_receive {:vxpipe_clip, ^job, {:error, _}}, 2_500
    assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
    refute_received {:vxpipe_clip, ^job, {:ok, _}}
  end

  test "a blocked supervisor cannot stall cancellation indefinitely", %{
    supervisor: supervisor
  } do
    {job, provider, _} = start_clip(supervisor, <<1, 0>>, deadline(4_000))
    monitor = Process.monitor(provider)
    tasks = start_supervised!({Task.Supervisor, []})
    :ok = :sys.suspend(supervisor)

    try do
      request = Task.Supervisor.async(tasks, fn -> ClipJob.cancel(supervisor, job) end)
      assert {:ok, {:error, :timeout}} = Task.yield(request, 1_500)
    after
      :ok = :sys.resume(supervisor)
    end

    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1_000
  end

  test "a stopped admission queue cannot keep or launch a late clip", %{supervisor: supervisor} do
    binding = clip_binding()
    owner = start_supervised!({Task.Supervisor, []})
    :ok = :sys.suspend(supervisor)

    try do
      request =
        Task.Supervisor.async(owner, fn ->
          ClipJob.start(supervisor, binding, <<1, 0>>, deadline(400))
        end)

      assert {:ok, {:error, :timeout}} = Task.yield(request, 900)
    after
      :ok = :sys.resume(supervisor)
    end

    assert DynamicSupervisor.count_children(supervisor).active == 0
    refute_received {:allocated, _, _}
  end

  test "a suspended consumer cannot keep the clip and provider alive past expiry", %{
    supervisor: supervisor
  } do
    {job, provider, allocation} = start_clip(supervisor, <<1, 0>>, deadline(750))
    monitor = Process.monitor(job)
    provider_monitor = Process.monitor(provider)
    assert_receive {:clip_command, ^provider, {:audio, _}, _}, 1_000
    true = :erlang.suspend_process(allocation.consumer)

    try do
      assert_receive {:vxpipe_clip, ^job, {:error, :timeout}}, 1_500
      assert_receive {:DOWN, ^provider_monitor, :process, ^provider, _}, 1_000
      assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
      refute_received {:vxpipe_clip, ^job, _}
    after
      try do
        :erlang.resume_process(allocation.consumer)
      rescue
        ArgumentError -> :ok
      end
    end
  end

  test "the maximum 48 kHz mono clip reaches the provider once and one more sample is refused",
       %{supervisor: supervisor} do
    binding = clip_binding(48_000)
    pcm = :binary.copy(<<1, 0>>, 30 * 48_000)

    assert {:error, :invalid_clip} =
             ClipJob.start(supervisor, binding, pcm <> <<1, 0>>, deadline())

    refute_received {:allocated, _, _}

    assert {:ok, job} = ClipJob.start(supervisor, binding, pcm, deadline(5_000))
    monitor = Process.monitor(job)
    assert_receive {:allocated, provider, _}, 1_000
    assert submitted_bytes(provider, 0) == byte_size(pcm)
    assert_receive {:vxpipe_clip, ^job, {:ok, "bounded"}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
  end

  defp submitted_bytes(provider, total) do
    assert_receive {:clip_command, ^provider, command, reply}, 1_000

    case command do
      {:audio, chunk} ->
        GenServer.reply(reply, :ok)
        submitted_bytes(provider, total + byte_size(chunk))

      :finish ->
        :ok = final(provider, make_ref(), "bounded")
        :ok = emit(provider, :input_finished)
        GenServer.reply(reply, :ok)
        total
    end
  end

  test "empty, unaligned, over-budget or stale audio never allocates", %{supervisor: supervisor} do
    for pcm <- [<<>>, <<1>>, :binary.copy(<<0, 0>>, 16_000 * 31)] do
      assert {:error, _} = ClipJob.start(supervisor, clip_binding(), pcm, deadline())
    end

    assert {:error, _} = ClipJob.start(supervisor, clip_binding(), <<1, 0>>, deadline(0))
    assert {:error, _} = ClipJob.start(supervisor, clip_binding(), <<0, 0>>, deadline(10_000))

    refute_received {:allocated, _, _}
    assert DynamicSupervisor.count_children(supervisor).active == 0
  end

  defp ready_to_finish(supervisor, ends_at \\ deadline()) do
    {job, provider, _} = start_clip(supervisor, <<0, 0>>, ends_at)
    assert_receive {:clip_command, ^provider, {:audio, <<0, 0>>}, accept}, 1_000
    assert {:error, _} = emit(provider, :input_finished)
    GenServer.reply(accept, :ok)
    assert_receive {:clip_command, ^provider, :finish, finish}, 1_000
    {job, provider, finish}
  end

  defp start_clip(supervisor, pcm, ends_at \\ deadline()) do
    assert {:ok, job} = ClipJob.start(supervisor, clip_binding(), pcm, ends_at)
    assert_receive {:allocated, provider, allocation}, 1_000
    {job, provider, allocation}
  end

  defp burst_final(provider) do
    final(provider, make_ref(), "burst")
  catch
    :exit, _ -> {:error, :provider_closed}
  end

  defp clip_binding(rate \\ 16_000) do
    options = [encoding: :linear16, sample_rate: rate]
    {:ok, descriptor} = ClipTestProvider.configure(options)

    assert {:ok, binding} =
             ClipRecognition.configure(
               ClipTestProvider.offer(),
               {ClipTestProvider, options},
               [observer: self()],
               descriptor.format
             )

    binding
  end

  defp final(provider, ref, text),
    do: emit(provider, :turn_ended, turn_ref: ref, text: text, endpointing: :provider_gap)

  defp emit(provider, kind, fields \\ []), do: GenServer.call(provider, {:emit, kind, fields})
  defp deadline(ms \\ 2_000), do: System.monotonic_time(:millisecond) + ms
end
