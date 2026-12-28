defmodule Vxpipe.Providers.Google.Duplex do
  @moduledoc "Private Gemini Live Duplex session configuration."
  alias Vxpipe.CallEngine.Speech.{Model, ModelLanguages, Opening}
  alias Vxpipe.Providers.Google.{STS, STSAgentConfig}

  @model "gemini-live-duplex-1"
  @url "wss://generativelanguage.googleapis.com/v1beta/interactions/live"
  @derive {Inspect, only: [:model, :language, :voice]}
  @enforce_keys [:headers, :voice, :language, :tools, :system_prompt, :opening]
  defstruct @enforce_keys ++ [url: @url, model: @model]

  @doc false
  def reattach?(requested, clean), do: requested and clean

  def models, do: [Model.new(@model, "Gemini Live Duplex 1", false, Model.free_voice("Fola"))]

  def public_options(options) do
    with true <- Keyword.keyword?(options),
         true <- length(Keyword.keys(options)) == length(Enum.uniq(Keyword.keys(options))),
         {:ok, opts} <-
           Keyword.validate(options,
             model: @model,
             voice: "Fola",
             language: "en-US",
             turn_control: "provider"
           ),
         @model <- opts[:model],
         "provider" <- opts[:turn_control],
         true <- STS.preset?(opts[:voice]),
         true <- ModelLanguages.valid?(:sts, "google", @model, [opts[:language]]) do
      {:ok, Map.new(opts)}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def new(options) do
    with true <- Keyword.keyword?(options),
         true <- length(Keyword.keys(options)) == length(Enum.uniq(Keyword.keys(options))),
         {private, public} = Keyword.split(options, [:api_key, :system_prompt, :tools, :opening]),
         {:ok, fields} <- public_options(public),
         key when is_binary(key) and byte_size(key) in 1..8192 <- private[:api_key],
         true <- Regex.match?(~r/\A[\x21-\x7E]+\z/, key),
         prompt = Keyword.get(private, :system_prompt, ""),
         tools = Keyword.get(private, :tools, []),
         :ok <- STSAgentConfig.validate(prompt, tools),
         opening = private[:opening],
         true <- is_nil(opening) or Opening.valid?(opening) do
      {:ok,
       %__MODULE__{
         headers: [{"x-goog-api-key", key}],
         voice: fields.voice,
         language: fields.language,
         tools: tools,
         system_prompt: prompt,
         opening: opening
       }}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def validate(%__MODULE__{headers: [{"x-goog-api-key", key}]} = config) do
    case new(
           api_key: key,
           voice: config.voice,
           language: config.language,
           system_prompt: config.system_prompt,
           tools: config.tools,
           opening: config.opening
         ) do
      {:ok, ^config} -> :ok
      _ -> {:error, :invalid_configuration}
    end
  end

  def validate(_), do: {:error, :invalid_configuration}
end
