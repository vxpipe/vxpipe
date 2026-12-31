defmodule Vxpipe.Gateway.Media.OutputInterruptLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.Media.OutputArbiter
  @moduletag :laws

  # Atoms represent the distinct processes. Runtime tests check request
  # identities across TTS delegation and per-recipient tokens.
  laws "only the producer and its callback can collect this receipt" do
    law(sts(), expects: OutputArbiter.interrupt_authorized?(:owner, :owner, :owner))
    law(callback(), expects: OutputArbiter.interrupt_authorized?(:owner, :owner, :worker))
    law(tts(), expects: OutputArbiter.interrupt_authorized?(:worker, :owner, :worker))
    law(unrelated(), expects: not OutputArbiter.interrupt_authorized?(:other, :owner, :worker))
  end

  laws "a queued matching completion survives retirement without inventing a receipt" do
    law(finished(),
      expects: OutputArbiter.interrupt_result(20, {:error, :wrong_turn}) == {:ok, 20}
    )

    law(idle(), expects: OutputArbiter.interrupt_result(nil, {:ok, 0}) == {:ok, 0})

    law(missing(),
      expects: OutputArbiter.interrupt_result(nil, {:error, :wrong_turn}) == {:error, :wrong_turn}
    )
  end
end
