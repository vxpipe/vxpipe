defmodule Vxpipe.CallEngine.Capability.TextToSpeech.Parts do
  @moduledoc false

  alias Vxpipe.CallEngine.Speech.Session

  @maximum_text_bytes 65_536

  # Store only byte lengths alongside the redacted requests. Never put the
  # approved text or unsent strings into inspectable process state.
  def plan(request, provider) do
    with true <- valid_request?(request),
         {:ok, parts} <- submissions(request, provider) do
      {:ok, prepare(request, Enum.map(parts, &byte_size/1), 0, 0, false)}
    else
      _ -> :error
    end
  end

  def next(current, played_ms) do
    prepare(
      current.request,
      current.remaining,
      current.prefix_bytes + byte_size(current.utterance.text),
      current.offset_ms + played_ms,
      current.started?
    )
  end

  defp prepare(request, [size | remaining], prefix_bytes, offset_ms, started?) do
    utterance =
      if prefix_bytes == 0 and remaining == [] do
        request
      else
        %{
          request
          | text: binary_part(request.text, prefix_bytes, size),
            correlation_id: Vxpipe.CallEngine.Id.generate(:event)
        }
      end

    %{
      request: request,
      utterance: utterance,
      prefix_bytes: prefix_bytes,
      remaining: remaining,
      offset_ms: offset_ms,
      started?: started?
    }
  end

  def interrupt(queue, requests) do
    {selected, retained} = Enum.split_with(:queue.to_list(queue), &(&1.request in requests))
    {Enum.map(selected, &{&1.request, 0}), :queue.from_list(retained)}
  end

  def unplayed(queue), do: Enum.map(:queue.to_list(queue), &{&1.request, 0})

  defp valid_request?(request) do
    Enum.all?(
      [
        request.tenant_id,
        request.room_id,
        request.incarnation_id,
        request.participant_id,
        request.source_participant_id,
        request.connection_id,
        request.command_id,
        request.correlation_id
      ],
      &(is_binary(&1) and byte_size(&1) > 0)
    ) and is_binary(request.text) and byte_size(request.text) > 0 and
      byte_size(request.text) <= @maximum_text_bytes and is_pid(request.output_sink)
  end

  # Only approved dynamic speech can span submissions. Other callers have their
  # own limits and playback protocols, including the configured local encoder.
  defp submissions(%{purpose: :agent_turn, text: text}, provider) do
    if function_exported?(provider, :validate_text, 1) or function_exported?(provider, :stream, 0),
      do: split(text, provider),
      else: {:ok, [text]}
  end

  defp submissions(request, _provider), do: {:ok, [request.text]}

  def split(text, provider) do
    validate = validator(provider)

    cond do
      not String.valid?(text) or String.trim(text) == "" ->
        :error

      fits?(text, validate) ->
        {:ok, [text]}

      true ->
        {leading, rest} = Enum.split_while(String.graphemes(text), &blank?/1)
        bounds = boundaries(rest, IO.iodata_length(leading), 0, text, validate, [])
        take_parts(text, validate, bounds, 0, [])
    end
  end

  # Installed adapters validate nonblank prefixes using byte, grapheme or
  # codepoint limits. A persistent transport may have only the session cap.
  defp validator(provider) do
    if Code.ensure_loaded?(provider) and function_exported?(provider, :validate_text, 1),
      do: &provider.validate_text/1,
      else: fn _ -> :ok end
  end

  @doc false
  def allowed?(size, accepted?),
    do: accepted? and size > 0 and size <= Session.maximum_text_bytes()

  defp fits?(text, validate), do: allowed?(byte_size(text), validate.(text) == :ok)
  defp blank?(cluster), do: String.trim(cluster) == ""

  # Give every nonblank grapheme as much of the following whitespace as
  # fits. Carry excess spaces to the next grapheme. This leaves the smallest
  # possible leading run for each following word, even across several gaps.
  defp boundaries([], _, _, _, _, acc), do: Enum.reverse(acc)

  defp boundaries([cluster | tail], offset, start, text, validate, acc) do
    {spaces, rest} = Enum.split_while(tail, &blank?/1)
    stop = offset + byte_size(cluster)
    next = stop + IO.iodata_length(spaces)
    boundary = attach_spaces(spaces, text, start, stop, next, validate)
    preferred = spaces != [] or cluster in ~w(! ? 。 ！ ？ ， 、)
    boundaries(rest, next, boundary, text, validate, [{boundary, preferred} | acc])
  end

  defp attach_spaces([], _, _, stop, _, _), do: stop

  defp attach_spaces(spaces, text, start, stop, next, validate) do
    if fits?(binary_part(text, start, next - start), validate) do
      next
    else
      bounds = Enum.scan(spaces, stop, fn space, pos -> pos + byte_size(space) end)
      offsets = List.to_tuple([stop | bounds])

      longest(text, validate, offsets, start, 0, tuple_size(offsets) - 1)
      |> then(&elem(offsets, &1))
    end
  end

  defp take_parts(text, _validate, [], offset, parts) when offset == byte_size(text),
    do: {:ok, Enum.reverse(parts)}

  defp take_parts(_, _, [], _, _), do: :error

  defp take_parts(text, validate, bounds, offset, parts) do
    candidates =
      Enum.take_while(bounds, fn {stop, _} -> stop - offset <= Session.maximum_text_bytes() end)

    offsets = List.to_tuple([offset | Enum.map(candidates, &elem(&1, 0))])
    count = longest(text, validate, offsets, offset, 0, tuple_size(offsets) - 1)

    if count > 0 do
      chosen =
        if elem(offsets, count) == byte_size(text),
          do: count,
          else: preferred_boundary(candidates, count)

      stop = elem(offsets, chosen)
      part = binary_part(text, offset, stop - offset)

      if fits?(part, validate),
        do: take_parts(text, validate, Enum.drop(bounds, chosen), stop, [part | parts]),
        else: :error
    else
      :error
    end
  end

  defp preferred_boundary(candidates, count) do
    candidates
    |> Enum.take(count)
    |> Enum.with_index(1)
    |> Enum.reverse()
    |> Enum.find_value(count, fn {{_, preferred}, index} ->
      if preferred and index * 2 >= count, do: index
    end)
  end

  # Prefixes end on whole graphemes and contain speech. Adapter acceptance
  # is monotone on these boundaries. Recheck the selected part before use.
  defp longest(_text, _validate, _bounds, _offset, low, low), do: low

  defp longest(text, validate, bounds, offset, low, high) do
    middle = div(low + high + 1, 2)
    prefix = binary_part(text, offset, elem(bounds, middle) - offset)

    if fits?(prefix, validate),
      do: longest(text, validate, bounds, offset, middle, high),
      else: longest(text, validate, bounds, offset, low, middle - 1)
  end
end
