defmodule Vxpipe.CallEngine.CallReadinessLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.CallLifecycle

  @moduletag :laws

  # Compare instants from one monotonic clock. The lifecycle decides when it
  # handles the request, independent of delivery of either the timer or reply.
  laws "only a pending call accepted before its startup deadline can open" do
    law(on_time(), expects: CallLifecycle.before_readiness_deadline?(19, 20))
    law(at_expiry(), expects: not CallLifecycle.before_readiness_deadline?(20, 20))
    law(expired(), expects: not CallLifecycle.before_readiness_deadline?(21, 20))
  end

  # Distinct integers stand for opaque OTP request references. The room tests
  # exercise queued failure, cancellation, delivery and replay of the actual reply.
  laws "a delayed confirmation belongs to one outstanding release" do
    law(original(), expects: confirm({:pending, 3}, 3, :ok) == :open)
    law(unrelated(), expects: confirm({:pending, 3}, 4, :ok) == {:pending, 3})
    law(rejected(), expects: confirm({:pending, 3}, 3, :error) != :open)
    law(consumed(), expects: confirm(:closed, 3, :ok) == :closed)
  end

  def confirm({:pending, token}, token, :ok), do: :open
  def confirm(current, _, _), do: current
end
