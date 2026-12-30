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

  # Only an initial installation can invalidate a candidate for another
  # sample. An authority, token, or track change fails the runtime checks.
  laws "recapture requires an installation without replacing either live binding" do
    law(generation(), expects: Readiness.first_binding?(nil, :first, nil, nil))
    law(origin(), expects: Readiness.first_binding?(:first, :first, nil, :live))
    law(both(), expects: Readiness.first_binding?(nil, :first, nil, :live))
    law(unchanged(), expects: not Readiness.first_binding?(:first, :first, nil, nil))
    law(reassigned(), expects: not Readiness.first_binding?(:first, :second, nil, :live))
    law(lost(), expects: not Readiness.first_binding?(nil, :first, :live, nil))
    law(rebound(), expects: not Readiness.first_binding?(nil, :first, :old, :new))
  end
end
