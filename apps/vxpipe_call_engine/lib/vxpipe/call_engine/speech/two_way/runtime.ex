defmodule Vxpipe.CallEngine.Speech.TwoWay.Runtime do
  @moduledoc """
  Attach authorized agent settings to an authenticated conversational session.
  The selected model, media, usage identity and credential stay fixed. A
  turn-based session can additionally request explicit response-start events.
  """
  alias Vxpipe.CallEngine.Speech.{NativeBinding, Offering, STSProvider, TwoWay}

  @invalid {:error, :invalid_configuration}

  def hosted?(session) do
    Offering.implements?(session, profile: 0, offerings: 0) and
      Offering.session?(session, STSProvider) and
      session.profile().protocol.speech_protocol().transport == :session
  end

  def config(session, options) do
    protocol = session.profile().protocol

    with {:ok, %^protocol{} = config} <- protocol.new(options),
         {:ok, _, _} <- NativeBinding.public(:sts, session, config) do
      {:ok, config}
    else
      _ -> @invalid
    end
  end

  def activate({session, config}, settings, activation) when is_struct(config) do
    with {:ok, proof} <- NativeBinding.pending(session, config, settings),
         {:ok, selected, final, descriptor} <-
           apply_activation(proof.offer, config, proof.descriptor, activation),
         ready = %{proof | config: final, descriptor: descriptor, phase: :ready},
         private = [config: final, speech_binding: ready],
         true <- NativeBinding.authorized?(session, descriptor, private) do
      {:ok, selected, private}
    else
      _ -> @invalid
    end
  end

  # Direct, unprepared sessions supply their own key and cannot take a plan's binding.
  def activate({session, options}, [], activation) do
    with true <- Offering.keywords?(options),
         [] <- Keyword.take(options, [:system_prompt, :tools, :opening]),
         {:ok, config} <- config(session, options),
         {:ok, offer, public} <- NativeBinding.public(:sts, session, config),
         {:ok, descriptor} <- session.configure(public),
         {:ok, selected, final, _} <- apply_activation(offer, config, descriptor, activation) do
      {:ok, selected, [config: final]}
    else
      _ -> @invalid
    end
  end

  def activate(_, _, _), do: @invalid

  # The application sends replies to this session. Its LLM owns the private prompt and tools.
  defp apply_activation(offer, config, descriptor, :speech_with_llm) do
    with true <- TwoWay.reply_by?(offer.rules.reasoning, :agent),
         true <- descriptor.llm_reply?,
         :ok <- offer.protocol.validate(config),
         public = offer.protocol.settings(config),
         {:ok, ^descriptor} <- offer.session.configure(public) do
      {:ok, {offer.session, public}, config, descriptor}
    else
      _ -> @invalid
    end
  end

  defp apply_activation(offer, config, descriptor, activation) do
    if TwoWay.reply_by?(offer.rules.reasoning, :provider),
      do: provider_activation(offer, config, descriptor, activation),
      else: @invalid
  end

  defp provider_activation(offer, config, descriptor, activation) do
    session = offer.session
    protocol = offer.protocol

    tools =
      Enum.map(activation.tools, fn tool ->
        %{
          "name" => tool.name,
          "description" => tool.description,
          "parametersJsonSchema" => tool.input_schema
        }
      end)

    final = protocol.activate(config, activation, tools)
    public = protocol.settings(final)

    public =
      if session.profile().response_start == :optional,
        do: public ++ [response_start?: true],
        else: public

    expected = %{descriptor | response_start?: true}

    with true <- final.speech_ref == config.speech_ref,
         :ok <- protocol.validate(final),
         {:ok, ^expected} <- session.configure(public) do
      {:ok, {session, public}, final, expected}
    else
      _ -> @invalid
    end
  rescue
    _ -> @invalid
  end
end
