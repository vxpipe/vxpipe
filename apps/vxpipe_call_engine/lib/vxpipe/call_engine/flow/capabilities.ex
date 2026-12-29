defmodule Vxpipe.CallEngine.Flow.Capabilities do
  @moduledoc false

  alias Vxpipe.CallEngine.FlowValidation
  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  @kinds [
    :speech_to_text,
    :llm,
    :text_to_speech,
    :speech_to_speech
  ]

  @decisions_kind [:decisions]

  defstruct speech_to_text: nil,
            llm: nil,
            text_to_speech: nil,
            speech_to_speech: nil,
            decisions: nil

  @type t :: %__MODULE__{
          speech_to_text: nil | CapabilitySelection.t(),
          llm: nil | CapabilitySelection.t(),
          text_to_speech: nil | CapabilitySelection.t(),
          speech_to_speech: nil | CapabilitySelection.t(),
          decisions: nil | CapabilitySelection.t()
        }

  def new(value, path, options \\ []) do
    code = :invalid_flow
    message = "The flow is invalid."
    decisions? = Keyword.get(options, :decisions?, false)

    allowed = if decisions?, do: @kinds ++ @decisions_kind, else: @kinds

    with {:ok, value} <- canonical(value, path),
         {:ok, input} <- FlowValidation.normalize_map(value, allowed, code, message, path),
         {:ok, speech_to_text} <- optional_selection(input, :speech_to_text, path),
         {:ok, llm} <- optional_selection(input, :llm, path),
         {:ok, text_to_speech} <- optional_selection(input, :text_to_speech, path),
         {:ok, speech_to_speech} <- optional_selection(input, :speech_to_speech, path),
         {:ok, decisions} <- decisions_selection(input, path, decisions?) do
      {:ok,
       %__MODULE__{
         speech_to_text: speech_to_text,
         llm: llm,
         text_to_speech: text_to_speech,
         speech_to_speech: speech_to_speech,
         decisions: decisions
       }}
    end
  end

  @doc false
  def canonical(value, path) when is_map(value) do
    value = current_providers(value)

    case Map.keys(Map.take(value, [:llm, "llm", :model_inference, "model_inference"])) do
      [] ->
        {:ok, value}

      ["llm"] ->
        {:ok, value}

      [key] ->
        {:ok, value |> Map.delete(key) |> Map.put("llm", Map.fetch!(value, key))}

      _ ->
        FlowValidation.invalid(
          :invalid_flow,
          "The flow is invalid.",
          path ++ ["llm"],
          "is duplicated"
        )
    end
  end

  def canonical(value, _path), do: {:ok, value}

  defp current_providers(value) do
    Enum.reduce([:speech_to_text, :text_to_speech, :speech_to_speech], value, fn kind, fields ->
      fields
      |> update_provider(kind, kind)
      |> update_provider(Atom.to_string(kind), kind)
    end)
  end

  defp update_provider(fields, field, kind) do
    case Map.get(fields, field) do
      %{"provider" => id} = selection ->
        Map.put(fields, field, %{
          selection
          | "provider" => CapabilitySelection.current_provider(kind, id)
        })

      %{provider: id} = selection ->
        Map.put(fields, field, %{
          selection
          | provider: CapabilitySelection.current_provider(kind, id)
        })

      _ ->
        fields
    end
  end

  def ref(%__MODULE__{decisions: ref}, :decisions), do: ref

  def ref(%__MODULE__{speech_to_text: ref}, :speech_to_text), do: ref
  def ref(%__MODULE__{llm: ref}, :llm), do: ref
  def ref(%__MODULE__{text_to_speech: ref}, :text_to_speech), do: ref
  def ref(%__MODULE__{speech_to_speech: ref}, :speech_to_speech), do: ref

  defp optional_selection(input, key, path) do
    case Map.fetch(input, key) do
      {:ok, value} ->
        CapabilitySelection.new(value, key, path ++ [Atom.to_string(key)])

      :error ->
        {:ok, nil}
    end
  end

  defp decisions_selection(input, path, true) do
    optional_selection(input, :decisions, path)
  end

  defp decisions_selection(input, path, false) do
    if Map.has_key?(input, :decisions) do
      FlowValidation.invalid(
        :invalid_flow,
        "The flow is invalid.",
        path ++ ["decisions"],
        "is not supported for this participant"
      )
    else
      {:ok, nil}
    end
  end
end
