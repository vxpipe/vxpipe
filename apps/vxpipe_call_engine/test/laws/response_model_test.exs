defmodule Vxpipe.CallEngine.ResponseModelTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Flow.TranscriptRequirements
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
    law(sent(), expects: not LLMReply.writable?(true, :finished, :speaker))
  end
end
