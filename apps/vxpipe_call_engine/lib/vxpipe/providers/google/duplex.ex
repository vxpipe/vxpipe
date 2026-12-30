defmodule Vxpipe.Providers.Google.Duplex do
  @moduledoc "Private Gemini Live Duplex session configuration."
  alias Vxpipe.CallEngine.Speech.{Offering, Opening, TwoWay}
  alias Vxpipe.Providers.Google.{DuplexSession, Speech, STSAgentConfig, Voices}

  @url "wss://generativelanguage.googleapis.com/v1beta/interactions/live"
  @derive {Inspect, only: [:model, :language, :voice]}
  @enforce_keys [:headers, :model, :voice, :language, :tools, :system_prompt, :opening]
  defstruct @enforce_keys ++ [:speech_ref, url: @url]

  @doc false
  def reattach?(requested, clean), do: requested and clean

  def offerings, do: Speech.offerings(__MODULE__)
  def models, do: Offering.models(__MODULE__)
  def speech_protocol, do: TwoWay.protocol(DuplexSession, %{extended: Voices})
  def public_settings(_offer, public), do: public

  def settings(config),
    do: [
      model: config.model,
      voice: config.voice,
      language: config.language,
      turn_control: "provider"
    ]

  def public_options(options) do
    with {:ok, offer} <- Speech.offering(__MODULE__, options), do: TwoWay.validate(offer, options)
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
         model: fields.model,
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

  def activate(config, activation, tools),
    do: %{
      config
      | system_prompt: activation.system_prompt,
        tools: tools,
        opening: activation.opening
    }

  def validate(%__MODULE__{headers: [{"x-goog-api-key", key}]} = config) do
    config = %{config | speech_ref: nil}

    case new(
           api_key: key,
           model: config.model,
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
