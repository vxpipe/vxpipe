defmodule Vxpipe.CallEngine.LiveTTSProfile do
  @moduledoc false
  import ExUnit.Assertions

  alias Vxpipe.Providers.LiveModels

  # These live cases credit one millisecond for every 48 bytes of mono PCM.
  def prepare(provider, tts, session, credentials) do
    name = Atom.to_string(provider)
    model = LiveModels.speech(name, :tts)
    voice = LiveModels.speech(name, :tts_voice)
    {:ok, config} = tts.new([model: model, voice: voice, sample_rate: 24_000] ++ credentials)
    options = tts.settings(config)

    assert {:ok, descriptor} = session.configure(options)
    assert %{channels: 1, sample_rate: 24_000, encoding: :linear16} = descriptor.format

    assert descriptor.usage_identity == %{
             provider: provider,
             model: model,
             provenance: :locally_measured
           }

    {config, options, descriptor}
  end
end
