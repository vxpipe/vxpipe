defmodule Vxpipe.Providers.SmallestAI.Hydra do
  @moduledoc "Server-side configuration and negotiation for Hydra v1.1."
  alias Vxpipe.CallEngine.Speech.{Models, Offering, TwoWay}
  alias Vxpipe.CallEngine.VoiceCatalog.NamedVoices
  alias Vxpipe.Providers.{APIKeyCredential, SmallestAI}
  alias Vxpipe.Providers.SmallestAI.{Connection, HydraSession}

  @model "hydra-v1.1"
  @enforce_keys [:api_key, :voice, :model]
  @derive {Inspect, only: [:voice, :model]}
  defstruct @enforce_keys ++ [:speech_ref, system_prompt: "", tools: []]

  def offerings,
    do:
      Offering.direct(:sts, :smallest_ai, __MODULE__, [
        Offering.entry(@model, Models.Hydra, :v1_1, true)
      ])

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @model)

  def speech_protocol do
    TwoWay.protocol(HydraSession, %{named: NamedVoices})
    |> Map.merge(%{streaming_agent_transcription?: true, wait_for_input_only?: true})
  end

  def public_settings(_offer, public), do: public
  def settings(config), do: [model: config.model, voice: config.voice, turn_control: "provider"]

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: TwoWay.validate(offer, options)
  end

  def new(options) do
    with true <- Offering.keywords?(options),
         {key, public} <- Keyword.pop(options, :api_key),
         :ok <- APIKeyCredential.validate("api_key", %{"api_key" => key}),
         {:ok, settings} <- public_options(public) do
      {:ok, %__MODULE__{model: settings.model, api_key: key, voice: settings.voice}}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def activate(config, activation, tools),
    do: %{config | system_prompt: activation.system_prompt, tools: Enum.map(tools, &tool/1)}

  defp tool(%{"name" => name, "description" => description, "parametersJsonSchema" => schema}),
    do: %{name: name, description: description, parameters: schema, type: "function"}

  def validate(%__MODULE__{} = config) do
    with {:ok, _} <- new([api_key: config.api_key] ++ settings(config)),
         true <- is_binary(config.system_prompt) and is_list(config.tools),
         true <- Enum.all?(config.tools, &valid_tool?/1) do
      :ok
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def validate(_), do: {:error, :invalid_configuration}

  defp valid_tool?(%{type: "function", name: name, parameters: schema}),
    do: is_binary(name) and is_map(schema)

  defp valid_tool?(_), do: false

  def connection(config),
    do: %Connection{
      url: SmallestAI.endpoint(),
      headers: [{"authorization", "Bearer " <> config.api_key}]
    }

  def setup(config) do
    session = %{
      voice: config.voice,
      instructions: config.system_prompt,
      output_audio_sample_rate: 16_000,
      extra_brain: false,
      generate_initial_response: false
    }

    session = if config.tools == [], do: session, else: Map.put(session, :tools, config.tools)
    %{type: "session.configure", session: session}
  end

  def accepted?(
        %{
          "instructions" => prompt,
          "voice" => voice,
          "output_audio_sample_rate" => 16_000,
          "extra_brain" => false
        } = accepted,
        config
      ) do
    config.voice == voice and config.system_prompt == prompt and
      Map.get(accepted, "generate_initial_response", false) == false and
      accepted_tools?(accepted, config.tools)
  end

  def accepted?(_, _), do: false

  defp accepted_tools?(%{"tools" => tools}, expected),
    do: tools == JSON.decode!(JSON.encode!(expected)) or (tools == nil and expected == [])

  defp accepted_tools?(_, _), do: true
end
