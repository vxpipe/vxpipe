defmodule Vxpipe.CallEngine.Speech.ContextTTSProvider do
  @moduledoc """
  A context-based realtime synthesis provider sharing one capability-owned
  socket across utterances. Each utterance gets a provider-shaped context
  identity with a provider-backed terminal; wire formats stay provider-owned.
  """

  @callback validate_text(String.t()) :: :ok | {:error, :invalid_text}
  @callback request_configuration(struct()) :: {:ok, struct()} | {:error, atom()}
  @callback connection_options(struct()) :: %{
              url: String.t(),
              headers: [{String.t(), String.t()}]
            }
  @callback new_context_id() :: {:ok, String.t()} | {:error, atom()}
  @callback open_utterance(struct(), String.t(), String.t()) :: [
              binary() | {:generate | :append, String.t(), binary()}
            ]
  @callback cancel_utterance(struct(), String.t()) ::
              String.t() | {:cancel, String.t(), String.t()} | nil | :replace_socket
  @callback close_utterance(struct(), String.t()) :: binary() | {:finish, String.t(), binary()}
  @callback close_socket(struct()) :: String.t() | nil
  @callback keepalive_payload(struct(), String.t()) :: String.t() | nil
  @callback decode_frame(binary()) ::
              {:ok, {:audio, String.t(), binary()}}
              | {:ok, {:timing, String.t(), term()}}
              | {:ok, {:timed, tuple(), tuple()}}
              | {:ok, {:last_audio, String.t(), binary()}}
              | {:ok, {:terminated | :audio_end, String.t()}}
              | {:ok, {:audio_final, String.t(), binary()}}
              | {:ok, {:final, String.t()}}
              | {:ok,
                 {:stream_error, String.t(),
                  :audio_truncated | :provider_timeout | :provider_capacity | :session_failed}}
              | {:ok, :ignore}
              | {:error, atom()}
  @callback configure_socket(struct()) :: binary()
  @callback receive_timeout() :: pos_integer()
  @callback finish_text_after() :: pos_integer()
  @callback credit_bytes(pos_integer()) :: pos_integer()
  @optional_callbacks finish_text_after: 0,
                      credit_bytes: 1,
                      decode_frame: 1,
                      configure_socket: 1,
                      receive_timeout: 0
  @callback validate_audio(binary()) :: {:audio, binary()} | {:error, atom()}

  alias Vxpipe.CallEngine.Speech.{ContextTTSSocket, NativeBinding, Offering}

  @invalid {:error, :invalid_configuration}

  def stream(protocol, timing, options \\ []) do
    %{
      protocol: protocol,
      transport: {:context, Keyword.get(options, :socket, ContextTTSSocket)},
      completion: :context_end,
      timing: timing,
      readiness: Keyword.get(options, :readiness, :initialized),
      interruption: Keyword.get(options, :interruption, :cancel)
    }
  end

  def protocol?(%{session: session, auth: auth, transport: {:context, socket}} = profile) do
    Offering.session?(session, __MODULE__) and Offering.implements?(session, stream: 0) and
      Map.take(profile, [:protocol, :transport, :completion, :timing, :readiness, :interruption]) ==
        session.stream() and
      auth in [:api_key, :regional, :optional_region, :origin] and
      profile.readiness in [:initialized, :provider_acknowledged] and
      stream?(profile.completion, profile.timing, profile.interruption) and wire?(session, socket)
  end

  def protocol?(_), do: false

  @doc false
  def stream?(completion, timing, interruption),
    do:
      completion == :context_end and
        timing in [:word, :character, :untimed_socket, :untimed_control] and
        interruption in [:cancel, :replace_socket, :drain_context]

  def wire?(session, wire),
    do:
      Offering.implements?(wire, accepts?: 1, start_link: 1, send_control: 2, close: 2) and
        wire.accepts?(session) == true

  @doc false
  def socket({:context, declared}, :error), do: declared
  def socket({:context, _}, {:ok, override}), do: override
  def socket(_, _), do: nil

  def transport(%Offering{session: session} = offer, options),
    do: transport(session, offer.protocol.speech_protocol().transport, options)

  def transport(session, declared, options) do
    with {:ok, settings} <- Keyword.validate(options, [:wire_module, wire_options: []]),
         wire = socket(declared, Keyword.fetch(settings, :wire_module)),
         true <- wire?(session, wire),
         true <- Keyword.keyword?(settings[:wire_options]) do
      {:ok, [wire_module: wire, wire_options: settings[:wire_options]]}
    else
      _ -> @invalid
    end
  end

  def configuration(session, config) do
    with {:ok, offer, settings} <- NativeBinding.public(:tts, session, config),
         {:context, _} <- offer.protocol.speech_protocol().transport do
      session.configure(settings)
    else
      _ -> @invalid
    end
  end
end
