defmodule Vxpipe.CallEngine.Speech.Realtime.Configuration do
  @moduledoc "Configuration for Realtime sessions with semantic VAD and room-owned interruption."
  alias Vxpipe.CallEngine.Speech.Realtime.RealtimeOpening
  alias Vxpipe.CallEngine.Speech.TwoWay.Profile

  def profile(protocol, input_rate) do
    %Profile{
      protocol: protocol,
      input_rate: input_rate,
      output_rate: 24_000,
      reasoning: :native,
      controls: ["provider"],
      timing: :untimed_final,
      settlement: :transcript_end,
      shape: :turns,
      barge_in: :room,
      continuity: :none,
      tool_cancellation?: true,
      hold: :stop,
      input_cutover: :close,
      provenance: :locally_measured,
      private_notices?: true
    }
  end

  def public_settings(offer, public),
    do:
      Map.merge(public, %{
        input_sample_rate: offer.rules.input_rate,
        output_sample_rate: offer.rules.output_rate
      })

  def settings(config) do
    language = if config.language, do: [language: config.language], else: []
    language ++ [model: config.model, voice: config.voice, turn_control: "provider"]
  end

  def activate(config, activation, tools) do
    greeting =
      case activation.opening do
        {:fixed, text} -> text
        _ -> nil
      end

    instructions = RealtimeOpening.session_instructions(activation.system_prompt, greeting)
    %{config | system_prompt: instructions, tools: tools}
  end
end
