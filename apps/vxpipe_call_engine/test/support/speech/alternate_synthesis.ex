defmodule Vxpipe.CallEngine.Speech.AlternateSynthesis do
  @moduledoc false
  alias Vxpipe.CallEngine.RoomRegistry

  alias Vxpipe.CallEngine.Speech.{
    Models,
    Offering,
    RequestTTSProvider,
    RequestTTSSession,
    Synthesis,
    TTSProvider
  }

  alias Vxpipe.CallEngine.VoiceCatalog.Query
  @behaviour TTSProvider
  @behaviour RequestTTSProvider

  @derive {Inspect, only: [:model]}
  defstruct [:model, :public, :speech_ref, :api_key]

  @variants [
    {"gemini-3.8-flash-tts", "gemini-3.8-flash-tts", Models.GeminiTTS, :flash_3_8, []},
    {"gemini-3.8-flash-lite-tts", "gemini-3.8-flash-lite-tts", Models.GeminiTTS, :flash_lite_3_8,
     []},
    {"gemini-3.1-flash-tts-preview", "gemini-3.1-flash-tts-preview", Models.GeminiTTS,
     :flash_3_1_preview, []},
    {"zenmux", "google/gemini-3.1-flash-tts-preview", Models.GeminiTTS, :flash_3_1_preview,
     [languages: [], language_default: "input_text", named_only: true]},
    {"fish_audio", "s2.1-pro", Models.FishS2, :pro_2_1, [sample_rates: [16_000]]},
    {"sarvam", "bulbul:v4-flash", Models.Bulbul, :flash_v4, []},
    {"sonic-3", "sonic-3", Models.Sonic, :v3,
     [protocol: __MODULE__.Words, sample_rates: [16_000]]},
    {"sonic-3.5", "sonic-3.5", Models.Sonic, :v3_5,
     [protocol: __MODULE__.Words, sample_rates: [16_000]]},
    {"sonic-3.6", "sonic-3.6", Models.Sonic, :v3_6,
     [protocol: __MODULE__.Words, sample_rates: [16_000]]},
    {"morse_code", "morse", Models.MorseTTS, :local,
     [protocol: __MODULE__.Tones, sample_rates: [16_000]]},
    {"morse_code_api", "morse_v1", Models.MorseTTS, :v1,
     [protocol: __MODULE__.Controls, sample_rates: [16_000]]},
    {"rime", "coda", Models.Coda, :coda,
     [protocol: __MODULE__.Estimates, sample_rates: [16_000], voice_default: "abril"]},
    {"inworld", "inworld-tts-2", Models.InworldTTS, :v2,
     [protocol: __MODULE__.Words, sample_rates: [16_000, 24_000]]},
    {"assemblyai", "assemblyai-tts-1", Models.AssemblyAITTS, :v1, [protocol: __MODULE__.Words]},
    {"mistral", "voxtral-mini-tts-3-0", Models.VoxtralTTS, :mini_3, []},
    {"minimax", "speech-2.8-turbo", Models.MiniMaxSpeech, :turbo_2_8,
     [protocol: __MODULE__.Words]}
  ]

  def offerings(order \\ :forward) do
    entries =
      for {host, id, model, variant, settings} <- @variants do
        entry =
          Offering.entry(
            "guest-" <> host,
            model,
            variant,
            host == "gemini-3.1-flash-tts-preview",
            settings
          )

        %{entry | upstream: "guest/" <> id}
      end

    host = %{
      provider: :guest,
      capability: :tts,
      limits: [],
      protocols: [
        __MODULE__,
        __MODULE__.Words,
        __MODULE__.Estimates,
        __MODULE__.Controls,
        __MODULE__.Tones
      ]
    }

    Offering.new(
      host,
      [protocol: __MODULE__],
      if(order == :reverse, do: Enum.reverse(entries), else: entries)
    )
  end

  def speech_protocol, do: profile(__MODULE__)

  def profile(protocol) do
    Synthesis.request_protocol(__MODULE__, protocol, {:guest_request, 1},
      sample_rates: [16_000, 24_000],
      language_source: :parameter,
      named_only: false,
      timing: protocol.timing(),
      voice_catalog: __MODULE__
    )
  end

  def filters, do: []
  def list(scope, query, _, _), do: Query.page([voice(scope)], query)
  def get(scope, id, _, _), do: {:ok, Enum.find([voice(scope)], &(&1.id == id))}

  defp voice(%{model: id}) do
    {:ok, offer} = offering(model: id)
    %{id: offer.rules.voice_default, name: "Guest", attributes: []}
  end

  defp offering(options),
    do: Offering.for_options(__MODULE__, options, "guest-gemini-3.1-flash-tts-preview")

  def new(options), do: prepare(__MODULE__, options)

  def prepare(protocol, options) do
    public = Keyword.delete(options, :api_key)

    with {:ok, %{protocol: ^protocol, id: id}} <- offering(public),
         {:ok, _} <- configure(public),
         {:ok, key} <- Keyword.fetch(options, :api_key) do
      {:ok, struct!(protocol, model: id, api_key: key, public: public)}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def settings(%{public: list}), do: list

  def settings(%{model: id} = public) do
    {:ok, offer} = offering(model: id)

    if offer.rules.rate_option?,
      do: Map.to_list(public),
      else: Map.to_list(Map.delete(public, :sample_rate))
  end

  @impl TTSProvider
  def models, do: Offering.models(__MODULE__)

  @impl TTSProvider
  def configure(options) do
    with {:ok, offer} <- offering(options), do: Synthesis.configure(offer, options)
  end

  @impl TTSProvider
  def start_link(options), do: RequestTTSSession.start_link(options, __MODULE__)
  @impl TTSProvider
  defdelegate speak(pid, reference, text), to: RequestTTSSession
  @impl TTSProvider
  defdelegate cancel(pid, reference, playback), to: RequestTTSSession
  @impl TTSProvider
  defdelegate close(pid), to: RequestTTSSession
  @impl RequestTTSProvider
  defdelegate validate_text(text), to: Models.GeminiTTS
  @impl RequestTTSProvider
  def request_configuration(config), do: RequestTTSProvider.configuration(__MODULE__, config)

  def timing, do: :untimed_socket
  def accepts?(protocol), do: protocol == __MODULE__

  def run(config, text, consume) do
    [{pid, _}] = Registry.lookup(RoomRegistry, {__MODULE__, config.model})

    if config.api_key == "offline-" <> config.model do
      send(
        pid,
        {:guest_synthesis, Offering.upstream(__MODULE__, config.model), text, :credential_matched}
      )

      timing = config.__struct__.timing()

      if timing in [:word, :estimated_word],
        do: :ok = consume.({:timing, {timing, [{text, 0, 1}]}})

      consume.(<<1, 0>>)
    else
      {:error, :invalid_configuration}
    end
  end
end
