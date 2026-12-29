defmodule Vxpipe.Providers.Deepgram.Flux do
  @moduledoc false

  alias Vxpipe.CallEngine.Speech.Protocols.Flux, as: Protocol
  @endpoint "wss://api.deepgram.com/v2/listen"

  @derive {Inspect, only: [:model, :encoding, :sample_rate]}
  @enforce_keys [:api_key, :model, :encoding, :sample_rate]
  defstruct @enforce_keys ++ [endpoint: @endpoint, language_hints: [], binding: nil]

  @type t :: %__MODULE__{
          api_key: String.t(),
          endpoint: String.t(),
          model: String.t(),
          encoding: :linear16 | :opus,
          sample_rate: pos_integer()
        }

  alias Vxpipe.Providers.Deepgram.Recognition

  defdelegate models(), to: Recognition

  def new(options) when is_list(options) do
    api_key = Keyword.get(options, :api_key)
    model = wire_model(options)
    encoding = Keyword.get(options, :encoding)
    sample_rate = Keyword.get(options, :sample_rate)

    if valid_api_key?(api_key) and validate_options(options) == :ok do
      {:ok,
       %__MODULE__{
         api_key: api_key,
         model: model,
         language_hints: Keyword.get(options, :language_hints, []),
         encoding: encoding,
         sample_rate: sample_rate
       }}
    else
      {:error, :invalid_configuration}
    end
  end

  @doc false
  def validate_options(options) do
    with {:ok, _} <- Recognition.configure(Keyword.delete(options, :api_key)), do: :ok
  end

  defdelegate wire_model(options), to: Recognition

  def valid_languages?(model, codes) do
    case Recognition.offering(model) do
      {:ok, offer} -> Vxpipe.CallEngine.Speech.STTOffering.valid_hints?(offer, codes)
      _ -> false
    end
  end

  def prepare(options, %{auth_kind: "api_key", payload: %{"api_key" => key}}),
    do: new(Keyword.put(options, :api_key, key))

  def prepare(_, _), do: {:error, :invalid_configuration}

  def standalone?(%__MODULE__{binding: nil, endpoint: @endpoint}), do: true
  def standalone?(_), do: false

  def public_options(config) do
    options = [model: config.model, encoding: config.encoding, sample_rate: config.sample_rate]

    if config.language_hints == [],
      do: options,
      else: Keyword.put(options, :language_hints, config.language_hints)
  end

  def connection_options(%__MODULE__{} = config) do
    {:ok, offer} = Recognition.offering(config.model)

    query =
      Protocol.query(offer.upstream, config.encoding, config.sample_rate, config.language_hints)

    %{
      url: config.endpoint <> "?" <> query,
      headers: [{"Authorization", "Token " <> config.api_key}]
    }
  end

  def media_format(%__MODULE__{} = config) do
    %{codec: config.encoding, sample_rate: config.sample_rate}
  end

  def usage_identity(%__MODULE__{} = config) do
    [name: "deepgram", model: config.model]
  end

  defdelegate decode(payload), to: Protocol
  defdelegate maximum_message_bytes(), to: Protocol

  defp valid_api_key?(value), do: is_binary(value) and byte_size(String.trim(value)) > 0
end
