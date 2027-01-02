defmodule Vxpipe.CallEngine.ArchiveWriterLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.Archive.Writer
  @moduletag :laws

  # The subscriber matches the task reference before handling an outcome.
  laws "only a streaming writer can acknowledge a replacement context" do
    law(unchanged(), expects: Writer.outcome(:ok, :bound, true) == {:ok, :bound})
    law(accepted(), expects: Writer.outcome({:ok, :bound}, nil, true) == {:ok, :bound})

    law(legacy(next),
      expects: Writer.outcome({:ok, next}, nil, false) == {:discard, :invalid_writer_outcome}
    )

    law(retry(),
      expects: Writer.outcome({:retry, :temporary}, :bound, true) == {:retry, :temporary}
    )

    law(discard(),
      expects: Writer.outcome({:discard, :conflict}, :bound, true) == {:discard, :conflict}
    )
  end
end
