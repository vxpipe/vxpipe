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

  # Tags represent non-nil generation references. Runtime tests verify
  # provider identity, its ready state and an otherwise unchanged input.
  laws "a first installation must match the sampled recognizer" do
    law(installed(), expects: Readiness.installation(nil, :first, :first, :current) == :ok)
    law(pinned(), expects: Readiness.installation(nil, :first, :first, :resources) == :recapture)
    law(other(), expects: Readiness.installation(nil, :first, :second, :current) == :changed)
    law(stale(), expects: Readiness.installation(nil, :first, :second, :resources) == :changed)

    law(replaced(),
      expects: Readiness.installation(:first, :second, :second, :current) == :changed
    )

    law(rotated(),
      expects: Readiness.installation(:first, :second, :second, :resources) == :changed
    )

    law(probe(), expects: Readiness.installation(nil, :first, :first, :probe) == :changed)
  end

  # References stand for complete recognizer lifetimes. Runtime tests bind
  # the selected agent and the full set of permission intervals.
  laws "a first caller origin must belong to the ready recognizer" do
    law(current(),
      expects:
        Readiness.matching_origin?(:a, :a, %{allocation_generation: :a}, %{
          allocation_generation: :a
        })
    )

    law(wrong_provider(),
      expects:
        not Readiness.matching_origin?(:a, :b, %{allocation_generation: :a}, %{
          allocation_generation: :a
        })
    )

    law(stale_origin(),
      expects:
        not Readiness.matching_origin?(:a, :a, %{allocation_generation: :b}, %{
          allocation_generation: :b
        })
    )

    law(changed_interval(),
      expects:
        not Readiness.matching_origin?(:a, :a, %{allocation_generation: :a, input: 0}, %{
          allocation_generation: :a,
          input: 1
        })
    )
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
