defmodule Vxpipe.CallEngine.ResponseModelTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.{LLMReply, ResponsePath}
  @moduletag :laws

  laws "the response path determines the active capabilities" do
    law(text(), expects: ResponsePath.kinds(:llm_tts) == [:llm, :text_to_speech])
    law(native(), expects: ResponsePath.kinds(:native_speech) == [:speech_to_speech])
    law(assisted(), expects: ResponsePath.kinds(:speech_with_llm) == [:speech_to_speech, :llm])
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
