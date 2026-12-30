defmodule Vxpipe.CallEngine.Speech.TwoWay.Profile do
  @moduledoc """
  Session behavior promised by a two-way protocol. A model selects compatible
  behavior without choosing a socket or implementing the room's lifecycle.
  """
  alias Vxpipe.CallEngine.Speech.{Descriptor, LocalBinding, Offering, STSProvider, TwoWay}

  @enforce_keys [
    :protocol,
    :input_rate,
    :output_rate,
    :controls,
    :shape,
    :settlement,
    :barge_in,
    :hold,
    :continuity,
    :timing,
    :provenance,
    :reasoning,
    :tool_cancellation?,
    :private_notices?
  ]
  defstruct @enforce_keys ++
              [
                readiness: :provider_acknowledged,
                endpointing: :provider_semantic,
                input_transcript?: true,
                output_transcript?: true,
                response_start: :required,
                output_on_hold: :interrupt,
                input_cutover: nil,
                finish_usage?: false,
                audio_only_opening?: false
              ]

  def supports?(%{private_notices?: true}, :private_notice), do: true
  def supports?(%{audio_only_opening?: true}, :audio_only_opening), do: true
  def supports?(_, _), do: false

  def valid?(%__MODULE__{input_rate: input, output_rate: output} = profile) do
    is_integer(input) and input > 0 and is_integer(output) and output > 0 and
      Descriptor.valid_transcripts?(
        profile.input_transcript?,
        profile.output_transcript?,
        profile.settlement
      ) and
      Descriptor.valid_controls?(profile)
  end

  # Standalone providers without a declared offering rely on descriptor validation alone.
  def matches_descriptor?(session, %{kind: :sts} = descriptor) do
    if function_exported?(session, :profile, 0) do
      profile = session.profile()

      profile.input_transcript? == descriptor.input_transcript? and
        profile.output_transcript? == descriptor.output_transcript? and
        profile.settlement == descriptor.output_settlement and
        TwoWay.reply_by?(profile.reasoning, :agent) == descriptor.llm_reply?
    else
      true
    end
  end

  def matches_descriptor?(_session, _descriptor), do: true

  def supported?(%__MODULE__{} = profile, session) do
    Offering.session?(session, STSProvider) and
      Offering.implements?(session, profile: 0) and
      (profile.response_start == :absent or Offering.implements?(session, submit_input: 3)) and
      session.profile() === profile and valid?(profile) and
      Descriptor.valid_output_timing?(:sts, profile.timing) and
      is_boolean(profile.private_notices?) and
      is_boolean(profile.finish_usage?) and is_boolean(profile.audio_only_opening?) and
      (not profile.finish_usage? or Offering.implements?(session, finish_usage: 1)) and
      (profile.hold != :mute or Offering.implements?(session, set_input_hold: 2)) and
      (profile.continuity != :history_reseed or Offering.implements?(session, append_history: 2)) and
      optional_origins?(profile, session)
  end

  def supported?(_, _), do: false

  defp optional_origins?(%{response_start: mode}, session) when mode in [:absent, :optional],
    do: Offering.implements?(session, platform_event: 3, begin_opening: 3, send_tool_result: 3)

  defp optional_origins?(%{response_start: :required}, _), do: true
  defp optional_origins?(_, _), do: false

  def describe(offer, public, response_start?) do
    profile = offer.session.profile()
    turn = Map.get(public, :turn_control, "provider")
    {input_rate, output_rate} = rates(offer.rules, public, profile)

    Descriptor.new(
      kind: :sts,
      settings: public,
      input_format: pcm(input_rate),
      format: pcm(output_rate),
      usage_identity: %{
        provider: LocalBinding.usage_provider(offer),
        model: LocalBinding.usage_model(offer),
        provenance: profile.provenance
      },
      readiness: profile.readiness,
      endpointing: if(turn == "external", do: :external, else: profile.endpointing),
      speech_start?: turn != "external",
      turn_control: turn,
      turn_control_supported: offer.rules.controls,
      response_start?: response_start?,
      llm_reply?: TwoWay.reply_by?(profile.reasoning, :agent),
      input_transcript?: profile.input_transcript?,
      output_transcript?: profile.output_transcript?,
      output_timing: profile.timing,
      output_settlement: profile.settlement,
      output_shape: profile.shape,
      barge_in: profile.barge_in,
      continuity: profile.continuity,
      tool_cancellation?: profile.tool_cancellation?,
      hold: profile.hold,
      input_cutover: profile.input_cutover,
      output_on_hold: profile.output_on_hold
    )
  end

  defp rates(%{sample_rates: [_ | _]}, %{sample_rate: rate}, _profile), do: {rate, rate}
  defp rates(_, _, profile), do: {profile.input_rate, profile.output_rate}

  def pcm(rate),
    do: %{
      encoding: :linear16,
      container: :raw,
      sample_rate: rate,
      channels: 1,
      byte_order: :little,
      signed?: true
    }
end
