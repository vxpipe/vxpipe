defmodule Vxpipe.CallEngine.Speech.STTBindingLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.Media.Ingress.Readiness
  alias Vxpipe.CallEngine.Speech.STTBinding

  @moduletag :laws

  # Tags stand for the exact opaque configurations created at resolution. The
  # runtime tests exercise shared platform credentials and fresh binding refs.
  laws "a bound session accepts only its adapter and original configuration" do
    law(original(), expects: STTBinding.bound?(:one, :first, :one, :first))
    law(other_host(), expects: not STTBinding.bound?(:one, :first, :two, :first))
    law(other_tenant(), expects: not STTBinding.bound?(:one, :first, :one, :other))
  end

  # Tags represent non-nil generation references. Runtime tests check
  # selection, the ready provider, permission intervals and the microphone.
  laws "only the sampled recognizer may finish installing during inspection" do
    law(installed(), expects: Readiness.installing?(nil, :first, :first))
    law(another(), expects: not Readiness.installing?(nil, :first, :second))
    law(replaced(), expects: not Readiness.installing?(:first, :second, :second))
  end
end
