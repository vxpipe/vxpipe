defmodule Vxpipe.Providers.SpeechLabelLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.SpeechLabels
  @moduletag :laws

  # Static declarations come from the closed registry. Tests check each
  # concrete session module and the operational labels sent by CallEngine.
  laws "a telemetry alias cannot add a capability to a provider" do
    law(stt(), expects: SpeechLabels.declared?(%{stt: :recognition}, :stt))
    law(tts(), expects: SpeechLabels.declared?(%{tts: :synthesis}, :tts))
    law(sts(), expects: SpeechLabels.declared?(%{sts: :conversation}, :sts))
    law(missing(), expects: not SpeechLabels.declared?(%{stt: :recognition}, :tts))
    law(non_speech(), expects: not SpeechLabels.declared?(%{credential: :source}, :credential))
  end
end
