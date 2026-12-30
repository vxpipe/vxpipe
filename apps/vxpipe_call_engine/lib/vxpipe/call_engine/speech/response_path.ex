defmodule Vxpipe.CallEngine.Speech.ResponsePath do
  @moduledoc "Resolves the reply owner from the installed speech descriptor after inheritance."

  alias Vxpipe.CallEngine.Speech.Offerings

  @type t :: :llm_tts | :native_speech | :speech_with_llm
  @spec resolve(atom(), term()) :: t()
  def resolve(:llm, _selection), do: :llm_tts

  def resolve(:speech_to_speech, %{provider: provider, model: id}), do: lookup(provider, id)

  def resolve(:speech_to_speech, %{"provider" => provider, "model" => id}),
    do: lookup(provider, id)

  def resolve(:speech_to_speech, _incomplete), do: :native_speech

  defp lookup(provider, id) do
    case Offerings.for_selection(:sts, provider, id) do
      {:ok, offer} -> from_descriptor(Offerings.public_model(offer))
      _ -> :native_speech
    end
  end

  def from_descriptor(%{requires_llm: true}), do: :speech_with_llm
  def from_descriptor(_other), do: :native_speech

  def reply_source(:speech_with_llm), do: :agent
  def reply_source(_activation), do: :provider

  @doc "Select one authority for caller turns during a speech-to-speech call."
  def caller_source(nil, reply, configured?), do: caller_source(reply, configured?)
  def caller_source(pin, _, _) when pin in [:human_stt, :sts, :none], do: pin

  # Released calls let agent-authored speech use its own native caller turns.
  def caller_source(:agent, true), do: :sts
  def caller_source(_, true), do: :human_stt
  def caller_source(_, false), do: :sts

  def kinds(:llm_tts), do: [:llm, :text_to_speech]
  def kinds(:native_speech), do: [:speech_to_speech]
  def kinds(:speech_with_llm), do: [:speech_to_speech, :llm]
end
