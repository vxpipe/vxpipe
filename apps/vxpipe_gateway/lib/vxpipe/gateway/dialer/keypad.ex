defmodule Vxpipe.Gateway.Dialer.Keypad do
  @moduledoc """
  Serialized by the run owner. Keep recent answers after hangup, and a high
  water mark for the whole run. Prefixing command IDs with the sequence also
  prevents an evicted ID from being presented with a fresh sequence.
  """

  alias Vxpipe.Calls.PublicId

  @derive {Inspect, only: [:last]}
  @enforce_keys [:run_id]
  defstruct [:run_id, last: 0, entries: %{}, pending: %{}, order: :queue.new()]
  @limit 256
  @nonce ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/

  def new(run_id), do: %__MODULE__{run_id: run_id}

  def press(
        %{run_id: run} = ledger,
        %{run_id: run, command_id: id, sequence: n, activation_id: menu, key: key} = command,
        deliver
      )
      when map_size(command) == 5 and key in ~w(0 1 2 3 4 5 6 7 8 9 * #) and
             is_integer(n) and n in 1..2_147_483_647 and is_binary(menu) and
             byte_size(menu) in 1..128 and
             is_binary(id) and byte_size(id) in 38..47 do
    with [number, uuid] <- :binary.split(id, "."),
         true <- number == Integer.to_string(n) and Regex.match?(@nonce, uuid) do
      case Map.fetch(ledger.entries, id) do
        {:ok, {^command, _, answer}} -> {answer, ledger}
        {:ok, _} -> {{:error, :conflicting_key}, ledger}
        :error -> submit(ledger, command, deliver)
      end
    else
      _ -> {{:error, :invalid_keypad_input}, ledger}
    end
  end

  def press(ledger, _, _), do: {{:error, :invalid_keypad_input}, ledger}

  def status(ledger, id) do
    case Map.fetch(ledger.entries, id) do
      {:ok, {_, _, answer}} -> answer
      :error -> {:error, :unknown_key}
    end
  end

  defp submit(ledger, command, deliver) do
    cond do
      not fresh?(command.sequence, ledger.last) ->
        {{:error, :old_sequence}, ledger}

      is_nil(deliver) ->
        answer = {:error, :not_connected}
        {answer, remember(ledger, command, nil, answer)}

      true ->
        event = PublicId.uuid()
        answer = {:ok, outcome(deliver.(event, command.key, command.activation_id))}
        {answer, remember(ledger, command, event, answer)}
    end
  end

  def fresh?(sequence, last), do: sequence > last

  defp outcome({:ok, :applied}), do: %{status: :applied}
  defp outcome({:ok, :started}), do: %{status: :pending}

  defp outcome({:ok, {status, reason}}) when status in [:ignored, :failed],
    do: %{status: status, reason: to_string(reason)}

  defp outcome({:error, :invalid_keypad_input}), do: %{status: :failed, reason: "detached"}
  defp outcome(_), do: %{status: :unconfirmed}

  defp remember(ledger, command, event, answer) do
    id = command.command_id

    pending =
      if match?({:ok, %{status: status}} when status in [:pending, :unconfirmed], answer),
        do: Map.put(ledger.pending, event, id),
        else: ledger.pending

    trim(%{
      ledger
      | last: command.sequence,
        order: :queue.in(id, ledger.order),
        pending: pending,
        entries: Map.put(ledger.entries, id, {command, event, answer})
    })
  end

  defp trim(ledger) when map_size(ledger.entries) > @limit do
    {{:value, id}, order} = :queue.out(ledger.order)
    {{_, event, _}, entries} = Map.pop!(ledger.entries, id)
    %{ledger | order: order, entries: entries, pending: Map.delete(ledger.pending, event)}
  end

  defp trim(ledger), do: ledger

  def reconcile(%{pending: pending} = ledger, _) when map_size(pending) == 0, do: ledger
  def reconcile(ledger, records), do: Enum.reduce(records, ledger, &settle/2)

  def seal(ledger) do
    entries =
      Enum.reduce(ledger.pending, ledger.entries, fn {event, id}, entries ->
        {command, ^event, _} = Map.fetch!(entries, id)
        Map.put(entries, id, {command, event, {:ok, %{status: :unconfirmed}}})
      end)

    %{ledger | entries: entries, pending: %{}}
  end

  @outcomes %{"applied" => :applied, "ignored" => :ignored, "failed" => :failed}
  defp settle(
         %{kind: :keypad_pressed, payload: %{"event_id" => event, "outcome" => status} = payload},
         ledger
       )
       when is_map_key(@outcomes, status) and is_map_key(ledger.pending, event) do
    {id, pending} = Map.pop!(ledger.pending, event)
    {command, ^event, _} = Map.fetch!(ledger.entries, id)
    answer = {:ok, %{status: Map.fetch!(@outcomes, status), reason: payload["reason"]}}
    %{ledger | pending: pending, entries: Map.put(ledger.entries, id, {command, event, answer})}
  end

  defp settle(_, ledger), do: ledger
end
