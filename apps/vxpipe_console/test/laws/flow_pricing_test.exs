defmodule Vxpipe.Console.FlowPricingLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Each flag means a rate is present, including an explicit zero. The
  # browser estimates base token rates only if all charge units are covered.
  def token_minute(input, output, assumed, covered),
    do: input and output and assumed and covered

  laws "a token estimate needs both rates and an assumption for every billable unit" do
    law(complete(), expects: token_minute(true, true, true, true))
    law(no_input(), expects: not token_minute(false, true, true, true))
    law(no_output(), expects: not token_minute(true, false, true, true))
    law(no_usage(), expects: not token_minute(true, true, false, true))
    law(other_charge(), expects: not token_minute(true, true, true, false))
  end
end
