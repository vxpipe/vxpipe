defmodule Vxpipe.Console.FlowDialerInspectionLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Browser model. Matching includes the request generation, run and exact
  # room incarnation. The observer supplies a monotonic revision per snapshot.
  def accept(authorized, matches, newer, finished, terminal),
    do: authorized and matches and newer and (not finished or terminal)

  laws "only an authorized newer result for this caller can update the panel" do
    law(revoked(binding, fresh, done, ended),
      expects: not accept(false, binding, fresh, done, ended)
    )

    law(wrong(fresh, done, ended), expects: not accept(true, false, fresh, done, ended))
    law(older(done, ended), expects: not accept(true, true, false, done, ended))
    law(live(), expects: accept(true, true, true, false, false))
    law(sealed(), expects: accept(true, true, true, true, true))
    law(late(), expects: not accept(true, true, true, true, false))
  end

  def display(allowed, ended, streaming), do: allowed and not (ended and streaming)

  laws "an ended review never retains live-only text" do
    law(private_content(done, live), expects: not display(false, done, live))
    law(transient(), expects: not display(true, true, true))
    law(permitted(), expects: display(true, true, false))
  end
end
