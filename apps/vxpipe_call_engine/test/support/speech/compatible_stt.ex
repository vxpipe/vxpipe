defmodule Vxpipe.CallEngine.Speech.CompatibleSTT do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.STTProvider
  alias Vxpipe.CallEngine.Speech.{Models, Protocols, STTOffering, STTOfferings, STTStream}

  @derive {Inspect, only: [:public]}
  defstruct [:account, :token, :public, :binding]
  @provider :fixture_flux
  @id "deepgram/flux"

  def offerings do
    limits = %{
      provider: @provider,
      protocols: [Protocols.Flux],
      encodings: [:linear16],
      controls: [:eager_end, :resume],
      max_hints: 0,
      vad: false
    }

    defaults = [
      protocol: Protocols.Flux,
      encodings: limits.encodings,
      controls: limits.controls,
      max_hints: 0,
      vad: false
    ]

    STTOfferings.new(limits, defaults, [
      %{
        id: @id,
        variant: :english,
        model: Models.Flux,
        default: true,
        upstream: "@fixture/flux",
        settings: []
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
           STTOfferings.fetch(offers, :stt, "fixture_flux", Keyword.get(options, :model)) do
      STTOffering.configure(offer, options)
    end
  end

  def selection(model, languages), do: {model, languages}
  def wire_module, do: Vxpipe.CallEngine.TestSpeechToTextTransport
  def standalone?(_), do: false
  def public_options(config), do: config.public

  def prepare(options, %{auth_kind: "api_key", payload: %{"account" => account, "token" => token}})
      when is_binary(account) and is_binary(token) and byte_size(token) > 0 do
    if Regex.match?(~r/\A[a-z0-9]+\z/, account),
      do: {:ok, %__MODULE__{public: options, account: account, token: token}},
      else: {:error, :invalid_account}
  end

  def prepare(_, _), do: {:error, :invalid_credential}

  def connection_options(config) do
    {:ok, [offer]} = offerings()
    %{path: [config.account, offer.upstream], authenticated?: config.token == "synthetic-token"}
  end

  @impl true
  def start_link(opts), do: STTStream.start_link(__MODULE__, opts)
  @impl true
  defdelegate push_audio(pid, audio), to: STTStream
  @impl true
  defdelegate input_activity(pid, event), to: STTStream
  @impl true
  defdelegate close(pid), to: STTStream
end
