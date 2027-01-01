defmodule Vxpipe.Console.InterruptedSpeech do
  @moduledoc "Reconcile a retained playback cutoff with its original transcript row."

  alias Vxpipe.CallEngine.Archive.MessagePayload
  alias Vxpipe.Console.CompletedSpeech

  def index(facts) do
    generated =
      for %{kind: :agent_output_generated} = fact <- facts, into: %{}, do: {fact.id, fact}

    cuts =
      Enum.reduce(facts, %{}, fn
        %{
          kind: :agent_output_delivered,
          payload: %{"cutoff" => _, "output_id" => id, "text" => prefix}
        } = fact,
        acc
        when is_binary(prefix) ->
          record(acc, Map.get(generated, id), fact, prefix)

        _, acc ->
          acc
      end)

    Enum.reduce(generated, %{}, fn {id, entry}, acc ->
      case Map.get(cuts, scope(entry)) do
        {^id, _first, text, revision} ->
          Map.put(acc, id, {text, revision})

        {original, receipt, _, _} ->
          if same_turn?(entry, receipt) and
               queued?(Map.fetch!(generated, original).sequence, entry.sequence, receipt.sequence),
             do: Map.put(acc, id, {"", receipt.sequence}),
             else: acc

        nil ->
          acc
      end
    end)
  end

  @doc false
  def queued?(first, current, revision), do: first < current and current < revision

  defp record(acc, %{payload: %{"will_be_spoken" => true}} = output, fact, prefix) do
    with true <- same_turn?(output, fact),
         %{text: text} <-
           MessagePayload.project(output.kind, output.payload, output.participant_id),
         true <- String.starts_with?(text, prefix) do
      Map.update(acc, scope(output), {output.id, fact, prefix, fact.sequence}, fn prior ->
        correct_playback(prior, output.id, fact, prefix)
      end)
    else
      _ -> acc
    end
  end

  defp record(acc, _, _, _), do: acc

  # A completed part can be archived while waiting for the active part's
  # receipt. Keep the first cut as the boundary for hiding queued outputs.
  defp correct_playback(
         {id, %{payload: %{"cutoff" => "playback"}, sequence: seq} = first, heard, seq} = prior,
         id,
         %{payload: %{"cutoff" => basis}} = fact,
         prefix
       )
       when basis in ~w(receipt word character estimated_word) do
    if extends?(seq, fact.sequence, byte_size(heard), byte_size(prefix)) and
         String.starts_with?(prefix, heard) and CompletedSpeech.consistent_policy?([first, fact]),
       do: {id, first, prefix, fact.sequence},
       else: prior
  end

  defp correct_playback(prior, _, _, _), do: prior

  @doc false
  def extends?(first, later, heard, confirmed), do: later > first and confirmed > heard

  defp same_turn?(a, b) do
    a.sequence < b.sequence and scope(a) == scope(b) and
      is_binary(a.command_id) and is_binary(a.connection_id) and is_binary(a.correlation_id) and
      a.source_policy["save_transcripts"] == true and b.source_policy["save_transcripts"] == true and
      CompletedSpeech.consistent_policy?([a, b])
  end

  defp scope(fact),
    do:
      {fact.participant_id, fact.activation_id, fact.source_participant_id, fact.connection_id,
       fact.command_id, fact.correlation_id}

  def revision(
        %{kind: :agent_output_generated, payload: %{"will_be_spoken" => true}} = entry,
        index
      ) do
    Map.get(index, entry.id)
  end

  def revision(_, _), do: nil
end
