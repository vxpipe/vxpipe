defmodule Vxpipe.CallEngine.Speech.ResponsePath do
  @moduledoc "Resolves the reply owner from the installed speech descriptor after inheritance."

  alias Vxpipe.Providers.Registry

  @type t :: :llm_tts | :native_speech | :speech_with_llm
  @spec resolve(atom(), term()) :: t()
  def resolve(:llm, _selection), do: :llm_tts

  def resolve(:speech_to_speech, %{provider: provider, model: id}), do: lookup(provider, id)

  def resolve(:speech_to_speech, %{"provider" => provider, "model" => id}),
    do: lookup(provider, id)

  def resolve(:speech_to_speech, _incomplete), do: :native_speech

  defp lookup(provider, id) do
    with true <- is_binary(provider) and is_binary(id),
         {:ok, adapter} <- Registry.resolve_capability(provider, :sts) do
      adapter.models() |> Enum.find(&(&1.id == id)) |> from_descriptor()
    else
      _unsupported -> :native_speech
    end
  end

  def from_descriptor(%{requires_llm: true}), do: :speech_with_llm
  def from_descriptor(_other), do: :native_speech

  @doc "Select one authority for caller turns during a speech-to-speech call."
  def caller_source(:agent, true), do: :sts
  def caller_source(_, true), do: :human_stt
  def caller_source(_, false), do: :sts

  def kinds(:llm_tts), do: [:llm, :text_to_speech]
  def kinds(:native_speech), do: [:speech_to_speech]
  def kinds(:speech_with_llm), do: [:speech_to_speech, :llm]
end
