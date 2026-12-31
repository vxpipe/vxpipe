defmodule Vxpipe.CallEngine.ResponseModelTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Flow.TranscriptRequirements
  alias Vxpipe.CallEngine.PlanStartup.AgentTranscription
  alias Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources
  alias Vxpipe.CallEngine.RoomAuthority.SpeechReplies
  alias Vxpipe.CallEngine.Speech.{LLMReply, ResponsePath}
  @moduletag :laws

  laws "the response path determines the active capabilities" do
    law(text(), expects: ResponsePath.kinds(:llm_tts) == [:llm, :text_to_speech])
    law(native(), expects: ResponsePath.kinds(:native_speech) == [:speech_to_speech])
    law(assisted(), expects: ResponsePath.kinds(:speech_with_llm) == [:speech_to_speech, :llm])
  end

  laws "one caller turn source stays active across shared recognizer configurations" do
    law(delegated(), expects: ResponsePath.caller_source(:agent, true) == :sts)
    law(alone(), expects: ResponsePath.caller_source(:agent, false) == :sts)
    law(human(), expects: ResponsePath.caller_source(:provider, true) == :human_stt)
    law(native_only(), expects: ResponsePath.caller_source(:provider, false) == :sts)
  end

  laws "a valid plan pin outranks runtime availability for both reply owners" do
    law(new_plan(), expects: Vxpipe.CallEngine.transcript_policy() == :selected)
    law(selected(), expects: ResponsePath.caller_source(:human_stt, :agent, true) == :human_stt)
    law(gap(), expects: ResponsePath.caller_source(:human_stt, :agent, false) == :human_stt)
    law(direct(), expects: ResponsePath.caller_source(:human_stt, :provider, false) == :human_stt)
    law(pinned_native(), expects: ResponsePath.caller_source(:sts, :agent, true) == :sts)
    law(legacy(), expects: ResponsePath.caller_source(nil, :agent, true) == :sts)
  end

  # The response path resolves each old caller and the Flow resolves its
  # replacement. Prior writers always depended on native agent output.
  laws "a legacy publication is reusable only when both speakers keep their source" do
    law(native_publication(), expects: TranscriptRequirements.matches_legacy?(:sts, :sts, :sts))

    law(independent_caller(),
      expects: TranscriptRequirements.matches_legacy?(:human_stt, :human_stt, :sts)
    )

    law(new_caller(), expects: not TranscriptRequirements.matches_legacy?(:sts, :human_stt, :sts))
    law(new_output(), expects: not TranscriptRequirements.matches_legacy?(:sts, :sts, :agent_stt))

    law(both_sides(),
      expects: not TranscriptRequirements.matches_legacy?(:human_stt, :human_stt, :agent_stt)
    )
  end

  # The compiled agent binding can be explicit or deliberately inherited.
  laws "only a required and pinned agent recognizer can consume output audio" do
    law(disabled(), expects: AgentTranscription.valid_source?(:none, true, false))
    law(disabled_binding(), expects: not AgentTranscription.valid_source?(:none, true, true))
    law(disabled_native(), expects: not AgentTranscription.valid_source?(:none, false, false))
    law(lost_pin(), expects: not AgentTranscription.valid_source?(nil, true, false))
    law(agent_selected(), expects: AgentTranscription.valid_source?(:agent_stt, true, true))
    law(missing(), expects: not AgentTranscription.valid_source?(:agent_stt, true, false))
    law(dormant(), expects: not AgentTranscription.valid_source?(:sts, false, true))
    law(no_need(), expects: not AgentTranscription.valid_source?(:agent_stt, false, true))
    law(no_pin(), expects: not AgentTranscription.valid_source?(nil, true, true))
    law(agent_native(), expects: AgentTranscription.valid_source?(:sts, false, false))
    law(agent_legacy(), expects: AgentTranscription.valid_source?(nil, false, false))
  end

  # Only the selected, authorized output recognizer can offer validated text.
  laws "a played clip can contribute words and an unavailable clip cannot" do
    law(heard(), expects: LLMReply.heard(20, "Heard.") == "Heard.")
    law(silent(), expects: is_nil(LLMReply.heard(0, "Generated.")))
    law(missing_text(), expects: is_nil(LLMReply.heard(20, nil)))
  end

  # The presenter receives a matching participant from a validated call.
  laws "inspection discloses only complete speaker labels" do
    law(label_native(), expects: TranscriptSources.inspection_pair(:sts, :sts) == {:sts, :sts})

    law(label_independent(),
      expects: TranscriptSources.inspection_pair(:human_stt, :sts) == {:human_stt, :sts}
    )

    law(label_absent(), expects: is_nil(TranscriptSources.inspection_pair(:none, :sts)))
    law(label_unknown(), expects: is_nil(TranscriptSources.inspection_pair(:sts, :unknown)))
    law(label_missing(), expects: is_nil(TranscriptSources.inspection_pair(:human_stt, nil)))
  end

  # The compiler supplies validated bindings and aggregates all agents before choosing.
  laws "selected caller recognition takes priority without falling back on a gap" do
    law(chosen(), expects: TranscriptRequirements.source(true, false, false, true) == :human_stt)
    law(required(), expects: TranscriptRequirements.source(true, true, false, true) == :human_stt)
    law(absent(), expects: TranscriptRequirements.source(false, true, false, true) == :missing)
    law(mixed(), expects: TranscriptRequirements.source(false, true, true, true) == :missing)

    law(unknown(),
      expects: TranscriptRequirements.source(false, false, true, true) == :unresolved
    )

    law(active_session(),
      expects: TranscriptRequirements.source(false, false, false, true) == :sts
    )

    law(people(), expects: TranscriptRequirements.source(false, false, false, false) == :none)
  end

  # Source authority comes from the room and turn identity is scoped to the activation.
  laws "only a fresh authorized commit can reserve inference or a queue slot" do
    law(fresh(), expects: SpeechReplies.fresh?(true, false, false))
    law(denied(), expects: not SpeechReplies.fresh?(false, false, false))
    law(replayed(), expects: not SpeechReplies.fresh?(true, true, false))
    law(queued(), expects: not SpeechReplies.fresh?(true, false, true))
    law(both(), expects: not SpeechReplies.fresh?(true, true, true))
  end

  laws "only a reply with no speech can retire without playout evidence" do
    law(failed_inference(), expects: LLMReply.unspoken?(:open, 0))
    law(streaming(), expects: not LLMReply.unspoken?(:open, 1))
    law(greeting(), expects: not LLMReply.unspoken?(:fixed, 0))
    law(interrupted(), expects: not LLMReply.unspoken?(:cancelled, 0))
  end

  # Identity comparison and authenticated speaker selection happen at the room boundary.
  laws "only the active open reply can pass speaker text to speech" do
    law(current(), expects: LLMReply.writable?(true, :open, :speaker))
    law(old(), expects: not LLMReply.writable?(false, :open, :speaker))
    law(tool(), expects: not LLMReply.writable?(true, :open, :tool))
    law(cancelled(), expects: not LLMReply.writable?(true, :cancelled, :speaker))
    law(early_evidence(), expects: not LLMReply.writable?(true, :awaiting_playback, :speaker))
    law(sent(), expects: not LLMReply.writable?(true, :finished, :speaker))
  end
end
