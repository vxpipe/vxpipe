defmodule Vxpipe.CallEngine.Speech.AlternateRecognition.Gemini do
  @moduledoc false
  use Vxpipe.CallEngine.Speech.AlternateRecognition.Protocol,
    input: Vxpipe.CallEngine.Speech.Models.GeminiTranscribe
end
