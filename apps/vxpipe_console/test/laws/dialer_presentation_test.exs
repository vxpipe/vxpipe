defmodule Vxpipe.Console.DialerPresentationLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Console.CallInspectionPresenter
  @moduletag :laws

  # Calls checks sequence and variable gaps. The private buffer counts
  # rejected and dropped records independently of those gaps.
  laws "only a continuous private result with no lost records is complete" do
    law(intact(), expects: CallInspectionPresenter.dialer_complete?(false, 0))
    law(lost(), expects: not CallInspectionPresenter.dialer_complete?(false, 1))
    law(gap(), expects: not CallInspectionPresenter.dialer_complete?(true, 0))
  end
end
