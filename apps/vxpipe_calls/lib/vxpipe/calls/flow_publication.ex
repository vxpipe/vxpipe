defmodule Vxpipe.Calls.FlowPublication do
  @moduledoc "Choose a publication by canonical Flow source and the transcript behavior it installs."

  alias Vxpipe.CallEngine.Flow
  alias Vxpipe.CallEngine.Flow.CapabilityRequirements
  alias Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources
  alias Vxpipe.Calls.FlowModelFields

  @legacy %{transcript_policy: nil, transcript_sources: nil}

  defdelegate current(), to: Vxpipe.CallEngine, as: :transcript_policy

  @doc false
  def draft_check_policy(writer, []), do: writer
  def draft_check_policy(_writer, [_ | _]), do: :legacy

  def policy(@legacy), do: {:ok, :legacy}

  def policy(%{transcript_policy: "selected", transcript_sources: sources}) when is_map(sources),
    do: {:ok, :selected}

  def policy(_), do: {:error, :invalid_publication}

  def decide(draft, nil, nil, writer), do: publish(FlowModelFields.project(draft), writer)

  def decide(draft, live, event, writer) when is_map(live) do
    with {:ok, stored} <- policy(event) do
      canonical = FlowModelFields.project(draft)
      equal? = canonical == FlowModelFields.project(live)

      cond do
        not equal? and stored == :selected and writer == :legacy ->
          {:error, :publication_downgrade}

        not equal? ->
          publish(canonical, writer)

        stored == :legacy and writer == :legacy ->
          :unchanged

        true ->
          compare(canonical, stored, event.transcript_sources, writer)
      end
    end
  end

  def decide(_, _, _, _), do: {:error, :invalid_publication}

  defp compare(source, stored, previous, writer) do
    with {:ok, selected, equivalent?} <- choices(source) do
      same? = if stored == :legacy, do: equivalent?, else: previous == selected

      case transition(same?, writer) do
        :unchanged -> :unchanged
        :publish -> {:publish, %{transcript_policy: "selected", transcript_sources: selected}}
        :downgrade -> {:error, :publication_downgrade}
      end
    end
  end

  @doc false
  def transition(true, _writer), do: :unchanged
  def transition(false, :selected), do: :publish
  def transition(false, :legacy), do: :downgrade

  defp publish(_source, :legacy), do: {:publish, @legacy}

  defp publish(source, :selected) do
    with {:ok, selected, _} <- choices(source) do
      {:publish, %{transcript_policy: "selected", transcript_sources: selected}}
    end
  end

  defp choices(source) do
    with {:ok, flow} <- Flow.new(source, resource_id: "publication", revision: 1),
         {:ok, sources, equivalent?} <- CapabilityRequirements.transcript_choices(flow) do
      {:ok, encode(sources), equivalent?}
    else
      _ -> {:error, :invalid_transcript_sources}
    end
  end

  def encode(%TranscriptSources{} = sources) do
    %{
      "entry_caller" => sources.entry_caller,
      "caller" => Atom.to_string(sources.caller),
      "outputs" => Map.new(sources.outputs, fn {key, output} -> {key, Atom.to_string(output)} end)
    }
  end
end
