defmodule Vxpipe.Providers.SmallestAI.HydraOutput do
  @moduledoc "Hydra response identity, bounded audio buffering and credited playback."
  alias Vxpipe.CallEngine.Speech.{Channel, Event}

  # Bound the waiting audio, independently of total playback and STT capture.
  @max_bytes 1_920_000
  @max_chunks 4096

  def receive_packet(state, "barge_in", packet) do
    barge(state, packet["response_id"], packet["reason"])
  end

  def receive_packet(state, "created", %{"response" => %{"id" => id}})
      when is_binary(id) and byte_size(id) in 1..256 do
    cond do
      MapSet.member?(state.retired, id) -> {:ok, state}
      state.index >= 4096 or state.queued != nil -> :error
      state.reply != nil and (not state.reply.done? or state.reply.id == id) -> :error
      true -> create(%{state | cancelling: nil, index: state.index + 1}, id)
    end
  end

  def receive_packet(state, "done", %{"response" => %{"id" => id} = response}),
    do: route(state, id, "done", response)

  def receive_packet(state, type, %{"response_id" => id} = packet),
    do: route(state, id, type, packet)

  def receive_packet(_, type, _)
      when type in [
             "created",
             "done",
             "output_audio.delta",
             "output_audio.done",
             "function_call_arguments.done"
           ],
      do: :error

  def receive_packet(state, _, _), do: {:ok, state}

  defp create(state, id) do
    context = state.pending || state.context

    if state.held? or is_nil(context) do
      cancel(%{state | retired: MapSet.put(state.retired, id)}, id)
    else
      reply = %{
        ref: make_ref(),
        id: id,
        index: state.index,
        context: context,
        output: nil,
        credit: nil,
        chunks: :queue.new(),
        bytes: 0,
        count: 0,
        calls: %{},
        seen: MapSet.new(),
        deferred: [],
        started?: false,
        audio_done?: false,
        done?: false,
        completed?: false,
        cut?: false
      }

      slot = if state.reply, do: :queued, else: :reply
      {:ok, Map.put(%{state | pending: nil}, slot, reply)}
    end
  end

  # A cancel acknowledgement may cross a natural cut or terminal. A subsequent
  # creation also proves that the previous generation has left the wire.
  defp barge(%{cancelling: id} = state, wire_id, _) when not is_nil(id) and wire_id in [id, nil],
    do: {:ok, %{state | cancelling: nil}}

  defp barge(state, _, "client_cancelled"), do: {:ok, state}
  defp barge(%{reply: nil} = state, nil, _), do: {:ok, state}
  defp barge(%{queued: %{id: id}} = state, id, _), do: {:ok, drop_reply(state, :queued)}
  defp barge(%{reply: %{id: id}} = state, id, _), do: cut(state, :provider)

  defp barge(state, nil, _) do
    # Untagged Hydra barge-in flushes all scheduled audio.
    state = if state.queued, do: drop_reply(state, :queued), else: state
    cut(state, :provider)
  end

  defp barge(state, id, _), do: stale(state, id)

  defp route(%{cancelling: id} = state, id, "done", _) when not is_nil(id),
    do: {:ok, %{state | cancelling: nil}}

  defp route(%{reply: %{id: id, cut?: true}} = state, id, _, _), do: {:ok, state}

  defp route(%{reply: %{id: id}} = state, id, "done", %{"status" => "cancelled"}),
    do: cut(state, :provider)

  defp route(%{queued: %{id: id}} = state, id, "done", %{"status" => "cancelled"}),
    do: {:ok, drop_reply(state, :queued)}

  defp route(%{reply: %{id: id} = reply} = state, id, type, packet),
    do: update(state, :reply, packet(state, reply, type, packet))

  defp route(%{queued: %{id: id} = reply} = state, id, type, packet),
    do: update(state, :queued, packet(state, reply, type, packet))

  defp route(state, id, _, _), do: stale(state, id)

  defp stale(state, id),
    do: if(MapSet.member?(state.retired, id), do: {:ok, state}, else: :error)

  defp update(state, slot, {:ok, reply}), do: {:ok, Map.put(state, slot, reply)}
  defp update(_, _, _), do: :error

  defp packet(
         _,
         %{audio_done?: false, done?: false, count: count} = reply,
         "output_audio.delta",
         %{
           "delta" => delta
         }
       )
       when is_binary(delta) and count < @max_chunks do
    with {:ok, pcm} <- Base.decode64(delta),
         true <- byte_size(pcm) in 2..131_072 and rem(byte_size(pcm), 2) == 0,
         size when size <= @max_bytes <- reply.bytes + byte_size(pcm) do
      {:ok, %{reply | bytes: size, count: count + 1, chunks: :queue.in(pcm, reply.chunks)}}
    else
      _ -> :error
    end
  end

  defp packet(_, reply, "output_audio.done", _), do: {:ok, %{reply | audio_done?: true}}

  defp packet(state, %{done?: false} = reply, "function_call_arguments.done", %{
         "call_id" => id,
         "name" => name,
         "arguments" => arguments
       })
       when is_binary(id) and byte_size(id) in 1..256 and is_binary(arguments) and
              byte_size(arguments) <= 65_536 do
    ref = make_ref()

    with true <- MapSet.size(reply.seen) < 32 and not MapSet.member?(reply.seen, id),
         true <- Enum.any?(state.config.tools, &(&1.name == name)),
         {:ok, args} when is_map(args) <- JSON.decode(arguments),
         :ok <-
           Event.emit(state.channel, :tool_call,
             turn_ref: reply.ref,
             call_ref: ref,
             tool_name: name,
             arguments: args,
             response_context: reply.context
           ) do
      {:ok, %{reply | calls: Map.put(reply.calls, ref, id), seen: MapSet.put(reply.seen, id)}}
    else
      _ -> :error
    end
  end

  defp packet(_, %{audio_done?: true, calls: calls} = reply, "done", %{"status" => "completed"})
       when map_size(calls) == 0, do: {:ok, %{reply | done?: true}}

  defp packet(_, _, type, _)
       when type in ["done", "output_audio.delta", "function_call_arguments.done"], do: :error

  defp packet(_, reply, _, _), do: {:ok, reply}

  def tool_result(state, ref, result) do
    cond do
      MapSet.member?(state.retired_calls, ref) ->
        {:ok, %{state | retired_calls: MapSet.delete(state.retired_calls, ref)}}

      state.reply && is_map_key(state.reply.calls, ref) ->
        answer(state, :reply, ref, result)

      state.queued && is_map_key(state.queued.calls, ref) ->
        answer(state, :queued, ref, result)

      true ->
        :error
    end
  end

  defp answer(state, slot, ref, result) do
    reply = Map.fetch!(state, slot)
    {id, calls} = Map.pop!(reply.calls, ref)
    item = %{type: "function_call_output", call_id: id, output: JSON.encode!(result)}
    packets = [%{type: "conversation.item.create", item: item}, %{type: "response.create"}]
    reply = %{reply | calls: calls, deferred: reply.deferred ++ packets}
    flush(Map.put(state, slot, reply), slot)
  rescue
    _ -> :error
  end

  def resume(state) do
    with {:ok, next} <- flush(%{state | held?: false}, :reply), do: flush(next, :queued)
  end

  defp flush(%{held?: true} = state, _), do: {:ok, state}

  defp flush(state, slot) do
    case Map.fetch!(state, slot) do
      nil ->
        {:ok, state}

      reply ->
        if Enum.all?(reply.deferred, &(write(state, &1) == :ok)),
          do: {:ok, Map.put(state, slot, %{reply | deferred: []})},
          else: :error
    end
  end

  def write(state, packet), do: state.wire_module.write(state.wire, {:text, JSON.encode!(packet)})

  def drain(%{reply: nil} = state), do: {:ok, state}

  # Function calls may precede the first audio on the same response. Never
  # allocate playback for an empty reply or for an unplayed successor.
  def drain(%{reply: %{started?: false, count: 0, done?: true}} = state),
    do: drain(retire(state))

  def drain(%{reply: %{started?: false, count: count} = reply} = state) when count > 0 do
    with :ok <-
           Event.emit(state.channel, :response_started,
             turn_ref: reply.ref,
             response_context: reply.context,
             response_index: reply.index
           ),
         do: {:ok, %{state | reply: %{reply | started?: true}}}
  end

  def drain(%{reply: reply} = state)
      when is_nil(reply.output) or not is_nil(reply.credit) or reply.completed?,
      do: {:ok, state}

  def drain(%{reply: reply} = state) do
    case :queue.out(reply.chunks) do
      {{:value, pcm}, rest} ->
        with {:ok, credit} <- Channel.submit(state.channel, reply.output, pcm),
             do:
               {:ok,
                %{
                  state
                  | reply: %{
                      reply
                      | credit: credit,
                        chunks: rest,
                        count: reply.count - 1,
                        bytes: reply.bytes - byte_size(pcm)
                    }
                }}

      {:empty, _} when reply.done? ->
        with :ok <-
               Event.emit(state.channel, :output_completed,
                 turn_ref: reply.ref,
                 request_ref: reply.output
               ),
             do: {:ok, %{state | reply: %{reply | completed?: true}}}

      _ ->
        {:ok, state}
    end
  end

  def cut(%{reply: %{cut?: true}} = state, :discard), do: {:ok, retire(state)}
  def cut(%{reply: %{cut?: true}} = state, _), do: {:ok, state}

  def cut(%{reply: reply} = state, source) do
    with {:ok, state} <- interrupt(state, reply, source) do
      if source == :discard or not reply.started? do
        {:ok, retire(state)}
      else
        # The channel still owns a grant or an outstanding credit. Complete
        # that exact handle once, even when admission races the cut.
        state = forget_calls(state, reply)

        fenced = %{
          reply
          | done?: true,
            cut?: true,
            chunks: :queue.new(),
            count: 0,
            bytes: 0,
            calls: %{},
            deferred: []
        }

        {:ok, %{state | reply: fenced}}
      end
    end
  end

  defp interrupt(state, %{started?: true} = reply, :provider) do
    with :ok <- Event.emit(state.channel, :interrupted, turn_ref: reply.ref), do: {:ok, state}
  end

  defp interrupt(state, _, :provider), do: {:ok, state}
  defp interrupt(state, %{done?: true}, _), do: {:ok, state}
  defp interrupt(state, reply, _), do: cancel(state, reply.id)

  defp cancel(state, id) do
    with :ok <- write(state, %{type: "response.cancel"}) do
      Process.send_after(self(), {:cancel_timeout, id}, 5000)
      {:ok, %{state | cancelling: id}}
    end
  end

  def retire(state) do
    next = drop_reply(state, :reply)
    %{next | reply: next.queued, queued: nil}
  end

  defp drop_reply(state, slot) do
    reply = Map.fetch!(state, slot)
    state = forget_calls(state, reply)
    Map.put(%{state | retired: MapSet.put(state.retired, reply.id)}, slot, nil)
  end

  defp forget_calls(state, reply) do
    calls = Enum.reduce(Map.keys(reply.calls), state.retired_calls, &MapSet.put(&2, &1))
    %{state | retired_calls: calls}
  end
end
