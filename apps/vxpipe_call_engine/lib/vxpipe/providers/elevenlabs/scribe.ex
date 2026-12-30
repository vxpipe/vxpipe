defmodule Vxpipe.Providers.ElevenLabs.Scribe do
  @moduledoc false
  @endpoint "wss://api.elevenlabs.io/v1/speech-to-text/realtime"
  @model "scribe_v2_realtime"
  @live_model "scribe_v3_live"
  @vad_profile [
    vad_silence_threshold_secs: 1.5,
    vad_threshold: 0.4,
    min_speech_duration_ms: 100,
    min_silence_duration_ms: 100,
    keepalive_interval_ms: 500
  ]
  @enforce_keys [:api_key, :model, :encoding, :sample_rate, :language_code, :commit_strategy]
  @derive {Inspect, only: [:model, :encoding, :sample_rate, :language_code, :commit_strategy]}
  defstruct @enforce_keys ++ [speech_ref: nil, endpoint: @endpoint, secondary_languages: []]

  alias Vxpipe.CallEngine.Speech.{Models, Offering, Recognition}
  alias Vxpipe.Providers.ElevenLabs.{ScribeSocket, STTProtocol, STTSession}

  @variants [{@model, :realtime_v2}, {@live_model, :live_v3}]
  @ids Enum.map(@variants, &elem(&1, 0))

  def offerings do
    entries =
      Enum.map(@variants, fn {id, variant} ->
        Offering.entry(id, Models.Scribe, variant, id == @model)
      end)

    Offering.direct(:stt, :elevenlabs, __MODULE__, entries)
  end

  def speech_protocol do
    %{
      capability: :stt,
      session: STTSession,
      auth: :api_key,
      input: Models.Scribe,
      transport: {:wire, ScribeSocket},
      activity_options: true,
      controls: [:force_end_turn, :frame_input],
      max_hints: :all,
      vad: true,
      boundary: :forced,
      provenance: :locally_measured,
      readiness: :provider_acknowledged,
      endpointing: :provider_gap,
      speech_start_evidence: :transcript
    }
  end

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @model)

  def new(options) when is_list(options) do
    with true <- Offering.keywords?(options),
         {:ok, public} <- public_options(Keyword.drop(options, [:api_key])),
         key <- Keyword.get(options, :api_key),
         :ok <- Vxpipe.Providers.APIKeyCredential.validate("api_key", %{"api_key" => key}) do
      {:ok, struct(__MODULE__, Map.put(public, :api_key, key))}
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def new(_options), do: {:error, :invalid_configuration}

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: Recognition.validate(offer, options)
  end

  def settings(config) do
    [
      model: config.model,
      encoding: config.encoding,
      sample_rate: config.sample_rate,
      language_code: config.language_code,
      secondary_languages: config.secondary_languages,
      commit_strategy: config.commit_strategy
    ]
  end

  def configure(options) do
    with {:ok, offer} <- offering(options),
         {:ok, public} <- Recognition.validate(offer, options) do
      case public.commit_strategy do
        :vad ->
          Recognition.describe(offer, public)

        :manual ->
          Recognition.describe(offer, public,
            endpointing: :local_gap,
            without: [:frame_input, :force_end_turn],
            speech_start_evidence: nil
          )
      end
    end
  end

  def connection_options(%__MODULE__{} = config) do
    {:ok, offer} = offering(model: config.model)

    query =
      [
        model_id: offer.upstream,
        audio_format: "pcm_16000",
        commit_strategy: wire_strategy(config.commit_strategy)
      ] ++ vad_options(config.commit_strategy)

    query =
      if config.language_code,
        do: Keyword.put(query, :language_code, config.language_code),
        else: query

    %{
      url:
        config.endpoint <>
          "?" <>
          URI.encode_query(
            query ++ Enum.map(config.secondary_languages, &{:secondary_languages, &1})
          ),
      headers: [{"xi-api-key", config.api_key}]
    }
  end

  defdelegate encode_audio(audio), to: STTProtocol
  defdelegate commit(), to: STTProtocol
  defdelegate keepalive(), to: STTProtocol

  def decode(payload, commit_strategy \\ :manual, model \\ @model)

  def decode(payload, strategy, model) do
    case decode_with_profile(payload, strategy, model) do
      {:ok, {:ready, session_id, _profile}} -> {:ok, {:ready, session_id}}
      event -> event
    end
  end

  def decode_with_profile(payload, strategy, model)
      when strategy in [:manual, :vad] and model in @ids do
    case STTProtocol.decode(payload) do
      {:ok, {:ready, session_id, config}} ->
        if matching_configuration?(config, strategy, model),
          do: {:ok, {:ready, session_id, acknowledged_configuration(config, strategy, model)}},
          else: {:error, :invalid_message}

      event ->
        event
    end
  end

  def decode_with_profile(_payload, _strategy, _model), do: {:error, :invalid_message}

  def validate_acknowledgement(
        %{acknowledged: fields, missing: missing} = profile,
        strategy,
        model
      )
      when map_size(profile) == 2 and is_map(fields) and map_size(fields) <= 9 and
             not is_struct(fields) and
             is_list(missing) and strategy in [:manual, :vad] and model in @ids do
    keys = Enum.map(expected_configuration(strategy, model), &elem(&1, 0))

    if Map.keys(fields) -- keys == [] and missing == keys -- Map.keys(fields) and
         matching_configuration?(fields, strategy, model),
       do: {:ok, acknowledged_configuration(fields, strategy, model)},
       else: :error
  end

  def validate_acknowledgement(_profile, _strategy, _model), do: :error

  @doc "Accepts diagnostic evidence with all VAD fields; the configured strategy need not be echoed."
  def diagnostic_acknowledgement(profile) do
    with {:ok, %{missing: missing} = acknowledged} <-
           validate_acknowledgement(profile, :vad, "scribe_v2_realtime"),
         true <- missing in [[], ["commit_strategy"]] do
      {:ok, acknowledged}
    else
      _ -> :error
    end
  end

  defp expected_configuration(strategy, model) do
    [
      {"model_id", model},
      {"sample_rate", 16_000},
      {"audio_format", "pcm_16000"},
      {"commit_strategy", wire_strategy(strategy)}
    ] ++
      Enum.map(vad_options(strategy), fn {field, value} -> {Atom.to_string(field), value} end)
  end

  defp matching_configuration?(config, strategy, model) do
    Enum.all?(
      expected_configuration(strategy, model),
      fn {field, expected} ->
        case Map.fetch(config, field) do
          {:ok, ^expected} -> true
          :error -> true
          _mismatch -> false
        end
      end
    )
  end

  defp acknowledged_configuration(config, strategy, model) do
    {present, missing} =
      Enum.split_with(expected_configuration(strategy, model), fn {field, _value} ->
        Map.has_key?(config, field)
      end)

    %{acknowledged: Map.new(present), missing: Enum.map(missing, &elem(&1, 0))}
  end

  defp wire_strategy(:manual), do: "manual"
  defp wire_strategy(:vad), do: "vad"

  defp vad_options(:manual), do: []
  defp vad_options(:vad), do: @vad_profile
end
