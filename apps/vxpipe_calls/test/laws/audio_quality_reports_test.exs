defmodule Vxpipe.Calls.AudioQualityReportsLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Calls.AudioQualityReports
  @moduletag :laws

  # Database state and UTC heartbeat expiry are boolean inputs. These laws
  # check extra incompleteness independently of the observer's own gap flag.
  laws "missing final delivery prevents a complete archive" do
    law(ended(), expects: AudioQualityReports.incomplete?(false, true, false))
    law(lost(), expects: AudioQualityReports.incomplete?(false, false, true))
    law(live(), expects: not AudioQualityReports.incomplete?(false, false, false))
    law(done(), expects: not AudioQualityReports.incomplete?(true, true, true))
  end

  # Both candidates have the same verified call and stream key. A live read
  # previews the next write, so it cannot supersede a committed final.
  laws "only a newer preview may replace a provisional checkpoint" do
    law(newer(), expects: AudioQualityReports.use_preview?(false, 1, 2))
    law(older(), expects: not AudioQualityReports.use_preview?(false, 3, 2))
    law(replay(), expects: not AudioQualityReports.use_preview?(false, 2, 2))
    law(finalized(), expects: not AudioQualityReports.use_preview?(true, 1, 2))
  end

  laws "a missing live read does not immediately imply a missed checkpoint" do
    law(on_time(), expects: not AudioQualityReports.overdue?(30_000))
    law(allow_delivery(), expects: not AudioQualityReports.overdue?(34_999))
    law(missing(), expects: AudioQualityReports.overdue?(35_000))
  end
end
