defmodule Vxpipe.CallEngine.Speech.SegmentSTT do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.STTProvider
  alias Vxpipe.CallEngine.Speech.{
    Models,
    MultiSegmentProtocol,
    SegmentProtocol,
    STTOffering,
    STTOfferings,
    STTStream
  }

  @derive {Inspect, only: [:public]}
  defstruct [:key, :public, :binding]

  def offerings, do: catalog(MultiSegmentProtocol, 1)

  def catalog(protocol, max_hints) do
    limits = %{
      provider: :fixture_segments,
      protocols: [SegmentProtocol, protocol],
      encodings: [:linear16],
      controls: [],
      max_hints: 1,
      vad: true
    }

    defaults = [
      protocol: SegmentProtocol,
      encodings: limits.encodings,
      controls: [],
      max_hints: 0,
      vad: true
    ]

    STTOfferings.new(limits, defaults, [
      %{
        id: "deepgram/flux",
        variant: :english,
        model: Models.Flux,
        default: true,
        upstream: "english",
        settings: []
      },
      %{
        id: "deepgram/flux-multi",
        variant: :multi,
        model: Models.Flux,
        default: false,
        upstream: "multi",
        settings: [protocol: protocol, max_hints: max_hints]
      }
    ])
  end

  @impl true
  def models do
    {:ok, offers} = offerings()
    STTOfferings.models(offers)
  end

  @impl true
  def configure(options) do
    with {:ok, offers} <- offerings(),
         {:ok, offer} <-
           STTOfferings.fetch(offers, :stt, "fixture_segments", Keyword.get(options, :model)) do
      STTOffering.configure(offer, options)
    end
  end

  def selection(model, languages), do: {model, languages}
  def wire_module, do: Vxpipe.CallEngine.TestSpeechToTextTransport
  def standalone?(_), do: false
  def public_options(config), do: config.public

  def prepare(options, %{auth_kind: "api_key", payload: %{"api_key" => key}})
      when is_binary(key) and byte_size(key) > 0,
      do: {:ok, %__MODULE__{public: options, key: key}}

  def prepare(_, _), do: {:error, :invalid_credential}
  def connection_options(config), do: %{authenticated?: config.key == "synthetic"}

  @impl true
  def start_link(opts), do: STTStream.start_link(__MODULE__, opts)
  @impl true
  defdelegate push_audio(pid, audio), to: STTStream
  @impl true
  defdelegate input_activity(pid, event), to: STTStream
  @impl true
  defdelegate close(pid), to: STTStream
end
