defmodule Vxpipe.Calls.PhonePlanTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Calls.TelephonyPlanEncoding
  @moduletag :laws

  laws "only absent phone settings disappear from the stored plan" do
    law(legacy(),
      expects: TelephonyPlanEncoding.omit_unset(%{phone_handler: nil}, :phone_handler) == %{}
    )

    law(explicit(),
      expects:
        TelephonyPlanEncoding.omit_unset(%{phone_handler: %{}}, :phone_handler) == %{
          phone_handler: %{}
        }
    )

    law(staff(),
      expects:
        TelephonyPlanEncoding.omit_unset(%{ring_timeout_ms: 5000}, :ring_timeout_ms) == %{
          ring_timeout_ms: 5000
        }
    )
  end

  # Plan decoding validates active participants and credential identities separately.
  laws "only a complete transcript pin can cross the legacy wire boundary" do
    law(historical(), expects: TelephonyPlanEncoding.transcript_encoding?(%{}))

    law(partial(),
      expects: not TelephonyPlanEncoding.transcript_encoding?(%{transcript_policy: :selected})
    )

    law(unversioned(),
      expects: not TelephonyPlanEncoding.transcript_encoding?(%{transcript_sources: %{}})
    )

    law(nulls(),
      expects:
        not TelephonyPlanEncoding.transcript_encoding?(%{
          transcript_policy: nil,
          transcript_sources: nil
        })
    )

    law(omitted(),
      expects:
        TelephonyPlanEncoding.omit_unset(%{transcript_sources: nil}, :transcript_sources) == %{}
    )

    law(present(),
      expects:
        TelephonyPlanEncoding.omit_unset(%{transcript_policy: :selected}, :transcript_policy) ==
          %{transcript_policy: :selected}
    )
  end
end
