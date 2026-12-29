defmodule Vxpipe.Providers.SpeechLabels do
  @moduledoc """
  Indexes operational labels for trusted provider manifests. An alias covers
  a worker or a compound provider's session without registering a capability.
  """

  @speech [:stt, :tts, :sts]
  @type settings :: %{optional(:aliases) => keyword(module()), optional(:label) => atom()}
  @type index :: %{{:stt | :tts | :sts, module()} => atom()}

  @doc false
  def declared?(capabilities, kind),
    do: kind in @speech and Map.has_key?(capabilities, kind)

  @doc false
  def build!(declarations), do: Enum.reduce(declarations, %{}, &add_provider/2)

  defp add_provider({id, capabilities, settings}, labels) do
    label = Map.get(settings, :label, id)
    sessions = Map.to_list(Map.take(capabilities, @speech))
    aliases = Map.get(settings, :aliases, [])

    Enum.reduce(sessions ++ aliases, labels, fn {kind, session} = key, acc ->
      unless declared?(capabilities, kind) and valid_atom?(session) and valid_atom?(label) and
               not Map.has_key?(acc, key) do
        raise ArgumentError, "invalid or ambiguous speech telemetry declaration"
      end

      Map.put(acc, key, label)
    end)
  end

  defp valid_atom?(value), do: is_atom(value) and value not in [nil, true, false, :other]
end
