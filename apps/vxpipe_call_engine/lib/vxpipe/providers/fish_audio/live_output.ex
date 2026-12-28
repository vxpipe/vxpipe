defmodule Vxpipe.Providers.FishAudio.LiveOutput do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{Channel, Event}
  alias Vxpipe.Providers.FishAudio.Protocol

  def command(%{reply: nil} = state, context, {:speak, ref, text}) do
    if MapSet.member?(state.retired, ref) or MapSet.size(state.retired) >= 4096 do
      {:error, :stale_request}
    else
      id = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

      reply = %{
        ref: ref,
        id: id,
        context: context,
        text: "",
        output: nil,
        credit: nil,
        chunks: :queue.new(),
        bytes: 0,
        received_bytes: 0,
        start: nil,
        deadline: :start,
        receipt: nil,
        finished?: false,
        cancelled?: false,
        interrupted?: false,
        reported?: false,
        completed?: false
      }

      Process.send_after(self(), {:reply_timeout, ref, :start}, 15_000)
      append(%{state | reply: reply}, text)
    end
  end

  def command(
        %{reply: %{ref: ref, context: context, finished?: false, cancelled?: false, receipt: nil}} =
          state,
        context,
        {:speak, ref, text}
      ),
      do: append(state, text)

  def command(
        %{
          reply:
            %{ref: ref, context: context, finished?: false, cancelled?: false, receipt: nil} =
              reply
        } = state,
        context,
        {:finish, ref}
      ) do
    with :ok <- write(state, %{type: "reply.text", reply_id: reply.id, text: "", last: true}) do
      {:ok, %{state | reply: %{reply | finished?: true}}}
    end
  end

  def command(%{reply: %{ref: ref, context: context}} = state, context, {:cancel, ref}),
    do: cancel(state, ref)

  def command(_, _, _), do: {:error, :stale_request}

  defp append(%{reply: reply} = state, text) do
    with true <- String.valid?(text) and byte_size(text) + byte_size(reply.text) <= 65_536,
         :ok <- send_text(state, text, min(state.limits.text, state.limits.message - 256)) do
      {:ok, %{state | reply: %{reply | text: reply.text <> text}}}
    end
  end

  defp send_text(_, "", _), do: :ok

  defp send_text(state, text, limit) do
    size = min(byte_size(text), limit)
    {part, rest} = split(text, size)

    with :ok <-
           write(state, %{
             type: "reply.text",
             reply_id: state.reply.id,
             text: part,
             flush: rest == "",
             last: false
           }),
         do: send_text(state, rest, limit)
  end

  defp split(text, size) do
    <<part::binary-size(^size), rest::binary>> = text
    if String.valid?(part), do: {part, rest}, else: split(text, size - 1)
  end

  defp write(state, packet) do
    {:binary, data} = frame = Protocol.frame(packet)

    if byte_size(data) <= state.limits.message,
      do: state.wire_module.write(state.wire, frame),
      else: {:error, :message_limit}
  end

  def cancel(%{reply: %{ref: ref, cancelled?: false, receipt: nil} = reply} = state, ref) do
    with :ok <- write(state, %{type: "reply.cancel", reply_id: reply.id}) do
      {:ok, %{state | reply: discard(reply) |> deadline(:cancel, 5_000)}}
    end
  end

  def cancel(%{reply: %{ref: ref} = reply} = state, ref),
    do: {:ok, %{state | reply: discard(reply)}}

  def cancel(state, _), do: {:ok, state}

  defp deadline(reply, phase, limit) do
    Process.send_after(self(), {:reply_timeout, reply.ref, phase}, limit)
    %{reply | deadline: phase}
  end

  defp discard(reply), do: %{reply | cancelled?: true, chunks: :queue.new(), bytes: 0}

  def packet(%{reply: %{id: id} = reply} = state, %{"reply_id" => id, "type" => type} = packet) do
    case type do
      "reply.started" -> started(state, reply, packet["at_ms"])
      "reply.interrupted" -> interrupted(state, reply)
      "reply.done" -> receipt(state, reply, packet)
      _ -> {:ok, state}
    end
  end

  def packet(state, _), do: {:ok, state}

  defp started(state, %{start: nil, receipt: nil, cancelled?: false} = reply, at)
       when is_integer(at) and at >= 0 do
    index = state.index + 1

    with :ok <-
           Event.emit(state.channel, :response_started,
             turn_ref: reply.ref,
             response_context: reply.context,
             response_index: index
           ) do
      {:ok, %{state | index: index, reply: deadline(%{reply | start: at}, :playing, 120_000)}}
    end
  end

  defp started(state, _, _), do: {:ok, state}

  defp interrupted(state, %{receipt: receipt}) when not is_nil(receipt), do: {:ok, state}
  defp interrupted(state, %{interrupted?: true}), do: {:ok, state}

  defp interrupted(state, %{start: nil} = reply) do
    {:ok, %{state | reply: deadline(%{discard(reply) | interrupted?: true}, :cancel, 5_000)}}
  end

  defp interrupted(state, reply) do
    with :ok <- Event.emit(state.channel, :interrupted, turn_ref: reply.ref) do
      {:ok, %{state | reply: deadline(%{discard(reply) | interrupted?: true}, :cancel, 5_000)}}
    end
  end

  @doc false
  def confirmed?(aligned, complete, whole, cancelled),
    do: aligned or (complete and whole and not cancelled)

  defp receipt(state, %{receipt: receipt}, _) when not is_nil(receipt), do: {:ok, state}

  defp receipt(state, reply, %{"status" => status, "heard_text" => text} = packet)
       when status in ["completed", "interrupted", "cancelled"] and is_binary(text) do
    final = packet["audio_end_ms"]

    cond do
      not String.valid?(text) or not String.starts_with?(reply.text, text) ->
        {:error, :invalid_receipt}

      status == "completed" and not reply.finished? ->
        {:error, :premature_completion}

      is_nil(reply.start) and (reply.cancelled? or status != "completed") ->
        with :ok <- Event.emit(state.channel, :interrupted, turn_ref: reply.ref),
             do: retire(state)

      is_nil(reply.start) ->
        {:error, :missing_start}

      true ->
        aligned = packet["basis"] == "aligned"

        evidence =
          if is_integer(final) and final > reply.start and
               confirmed?(
                 aligned,
                 status == "completed",
                 text == reply.text,
                 reply.cancelled?
               ),
             do: {text, playback_boundary(aligned, final - reply.start, reply.received_bytes)},
             else: {"", 0}

        with {:ok, state} <- fence_terminal(state, status) do
          {:ok, %{state | reply: deadline(%{state.reply | receipt: evidence}, :settling, 15_000)}}
        end
    end
  end

  defp receipt(_, _, _), do: {:error, :invalid_receipt}

  # An estimated end cannot certify a partial playout. Output is mono 24 kHz s16le.
  @doc false
  def playback_boundary(true, interval, _bytes), do: interval
  def playback_boundary(false, interval, bytes), do: max(interval, div(bytes + 47, 48))

  defp fence_terminal(state, "completed"), do: {:ok, state}
  defp fence_terminal(state, _), do: interrupted(state, state.reply)

  def audio(%{reply: %{start: at, cancelled?: false, receipt: nil} = reply} = state, pcm)
      when is_integer(at) do
    bytes = reply.bytes + byte_size(pcm)

    if bytes <= 192_000 do
      {:ok,
       %{
         state
         | reply: %{
             reply
             | chunks: :queue.in(pcm, reply.chunks),
               bytes: bytes,
               received_bytes: reply.received_bytes + byte_size(pcm)
           }
       }}
    else
      {:error, :audio_overflow}
    end
  end

  def audio(state, _), do: {:ok, state}

  def drain(%{reply: nil} = state), do: {:ok, state}
  def drain(%{reply: %{output: nil}} = state), do: {:ok, state}
  def drain(%{reply: %{completed?: true}} = state), do: {:ok, state}

  def drain(%{reply: %{reported?: false, receipt: {text, ms}} = reply} = state) do
    with :ok <-
           Event.emit(state.channel, :output_transcript,
             turn_ref: reply.ref,
             output_ref: reply.output,
             audio_start_ms: 0,
             audio_end_ms: ms,
             text: text,
             final: true
           ) do
      drain(%{state | reply: %{reply | reported?: true}})
    end
  end

  def drain(%{reply: %{credit: credit}} = state) when is_reference(credit), do: {:ok, state}

  def drain(%{reply: reply} = state) do
    case :queue.out(reply.chunks) do
      {{:value, pcm}, rest} ->
        with {:ok, credit} <- Channel.submit(state.channel, reply.output, pcm) do
          {:ok,
           %{
             state
             | reply: %{reply | credit: credit, chunks: rest, bytes: reply.bytes - byte_size(pcm)}
           }}
        end

      {:empty, _} when reply.reported? ->
        with :ok <-
               Event.emit(state.channel, :output_completed,
                 turn_ref: reply.ref,
                 request_ref: reply.output
               ) do
          {:ok, %{state | reply: %{reply | completed?: true}}}
        end

      _ ->
        {:ok, state}
    end
  end

  def retire(state),
    do: {:ok, %{state | retired: MapSet.put(state.retired, state.reply.ref), reply: nil}}
end
