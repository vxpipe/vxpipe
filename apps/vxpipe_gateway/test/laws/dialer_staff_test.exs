defmodule Vxpipe.Gateway.DialerStaffLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Gateway.Dialer.Staff
  alias Vxpipe.Gateway.Telephony.{MediaAdmission, OutgoingLegLifecycle}
  @moduletag :laws
  # The operation has been consumed and the carrier resolved. Check again
  # on the transport worker because the supervisor may have delayed it.
  laws "a queued dial must still have a live private room and meter" do
    law(valid(), expects: Staff.dispatch?(true, true, true))
    law(expired(), expects: not Staff.dispatch?(false, true, true))
    law(orphan(), expects: not Staff.dispatch?(true, false, true))
    law(unmetered(), expects: not Staff.dispatch?(true, true, false))
  end

  # A dispatched private leg has reached expiry without a terminal event.
  # The atom stands for the single observer. OutgoingLegTest checks the
  # actual worker identity and termination under the supervised task.
  laws "a cutoff preserves the queued hangup without starting a second one" do
    law(queued(ref, drained, accepted),
      expects: Staff.cutoff_end({:observer, ref}, drained, accepted) == {:finish, :observer}
    )

    law(idle(), expects: Staff.cutoff_end(nil, true, false) == :send)
    law(accepted(), expects: Staff.cutoff_end(nil, true, true) == :skip)
    law(uncertain(accepted), expects: Staff.cutoff_end(nil, false, accepted) == :skip)
  end

  # The room PID and server deadline come from the admitted private leg.
  # The carrier control process can still be awaiting terminal evidence.
  laws "a surviving staff leg grants no media after room exit or the cutoff" do
    law(media(), expects: MediaAdmission.usable?(true, true))
    law(room_gone(), expects: not MediaAdmission.usable?(true, false))
    law(cutoff(), expects: not MediaAdmission.usable?(false, true))
    law(both_gone(), expects: not MediaAdmission.usable?(false, false))
  end

  # The leg has already authenticated and registered the exact service
  # and provider identity. Only its last step of media binding has failed.
  laws "only private media loss retains a verified identity for cancellation" do
    law(late(), expects: Staff.keep_for_hangup?(true, :media_admission_not_found))
    law(ordinary(), expects: not Staff.keep_for_hangup?(false, :media_admission_not_found))
    law(mismatch(), expects: not Staff.keep_for_hangup?(true, :media_binding_mismatch))
    law(invalid(), expects: not Staff.keep_for_hangup?(true, :invalid_media_binding))
  end

  # Model LegSupervisor.lookup_outgoing/1 at the instant of name resolution.
  # OutgoingLegTest holds the real registration open after the process exits.
  def outgoing_target(registered, alive) do
    if registered and alive, do: :found, else: :leg_not_found
  end

  laws "outgoing leg lookup excludes a retired owner before registry cleanup" do
    law(ringing(), expects: outgoing_target(true, true) == :found)
    law(awaiting_cleanup(), expects: outgoing_target(true, false) == :leg_not_found)
    law(removed(), expects: outgoing_target(false, false) == :leg_not_found)
    law(unrelated(), expects: outgoing_target(false, true) == :leg_not_found)
  end

  # Both ordinary and private late answers run the normal late-answer path.
  laws "a single answer cannot also initiate a second cancellation on adoption" do
    law(identity(), expects: OutgoingLegLifecycle.cancel_on_adoption?(:outgoing))
    law(terminal(), expects: not OutgoingLegLifecycle.cancel_on_adoption?(:ended))
    law(answer(), expects: not OutgoingLegLifecycle.cancel_on_adoption?(:answered))
  end
end
