defmodule Vxpipe.CallEngine.Speech.PersistentTTSProvider do
  @moduledoc """
  Binds an ordered synthesis stream to its own persistent socket. Each
  session owns its flush, interruption and terminal acknowledgement sequence.
  """
  alias Vxpipe.CallEngine.Speech.Offering

  @callback stream() :: map()

  @invalid {:error, :invalid_configuration}

  def protocol?(
        %{
          session: session,
          auth: :api_key,
          provenance: :provider_reported,
          transport: {:persistent, socket}
        } = profile
      ) do
    Offering.session?(session, __MODULE__) and
      Map.take(profile, [
        :protocol,
        :transport,
        :completion,
        :timing,
        :readiness,
        :interruption,
        :usage_label
      ]) == session.stream() and
      stream?(profile.completion, profile.timing, profile.interruption, profile.readiness) and
      wire?(session, socket)
  end

  def protocol?(_), do: false

  @doc false
  def stream?(completion, timing, interruption, readiness),
    do:
      (completion == :done and timing == :estimated_word and interruption == :drain and
         readiness == :initialized) or
        (completion == :speech_completed and timing == :receipt and interruption == :interrupt and
           readiness == :provider_acknowledged)

  # Some protocols select, configure and report a voice-specific wire name.
  def admitted?(offer, %{protocol: protocol, usage_label: :wire_model}),
    do:
      protocol == offer.protocol and
        Offering.implements?(protocol, wire_model?: 2, selection_options: 2)

  # Preserve the released usage atom for this protocol without deriving atoms from input.
  def admitted?(offer, %{protocol: protocol, usage_label: label}),
    do:
      protocol == offer.protocol and is_atom(label) and not is_nil(label) and
        Atom.to_string(label) == offer.id

  def admitted?(_, _), do: false

  def wire?(session, socket) do
    Offering.implements?(socket, accepts?: 1, start_link: 1, send_control: 2, close: 1) and
      socket.accepts?(session) == true
  end

  def transport(offer, options) do
    with {:persistent, default} <- offer.protocol.speech_protocol().transport,
         {:ok, settings} <- Keyword.validate(options, wire_module: default, wire_options: []),
         true <- wire?(offer.session, settings[:wire_module]),
         true <- Keyword.keyword?(settings[:wire_options]) do
      {:ok, [wire_module: settings[:wire_module], wire_options: settings[:wire_options]]}
    else
      _ -> @invalid
    end
  end

  def private?(session, private, timeouts \\ []) do
    with true <- Offering.keywords?(private),
         true <-
           Keyword.keys(private) --
             [:config, :speech_binding, :wire_module, :wire_options | timeouts] == [],
         {:persistent, default} <- session.stream().transport do
      wire?(session, Keyword.get(private, :wire_module, default)) and
        Keyword.keyword?(Keyword.get(private, :wire_options, []))
    else
      _ -> false
    end
  end
end
