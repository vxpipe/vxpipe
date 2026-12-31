defmodule Vxpipe.CallEngine.Speech.FiniteInputLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.FiniteInput
  @moduletag :laws

  # No audio has reached the provider yet. Arrival during the first push
  # only becomes valid once that push succeeds.
  laws "a rejected first push cannot release a final segment" do
    law(no_push(),
      expects:
        FiniteInput.accept(%{kind: :turn_ended}, %{finish: :awaiting_audio, input: nil}) ==
          {:error, :unexpected_final}
    )

    law(queued_push(),
      expects:
        FiniteInput.accept(%{kind: :turn_ended}, %{
          finish: :awaiting_audio,
          input: %{claimed?: false}
        }) ==
          {:error, :unexpected_final}
    )

    law(queued_finish(),
      expects:
        FiniteInput.accept(%{kind: :input_finished}, %{
          finish: :open,
          input: %{claimed?: false, command: %{operation: :finish_input}}
        }) ==
          {:error, :unexpected_terminal}
    )

    law(rejected_first(), expects: not FiniteInput.drainable?(:holding_final))
    law(accepted_first(), expects: FiniteInput.drainable?(:open))
    law(ordinary(), expects: FiniteInput.drainable?(:raw))

    law(refused(),
      expects: FiniteInput.pushed(%{finish: :holding_final}, {:error, :busy}) == :failed
    )

    law(first_push(),
      expects: FiniteInput.pushed(%{finish: :holding_final}, :ok) == {:ok, %{finish: :open}, :ok}
    )

    law(accepted_terminal(),
      expects:
        FiniteInput.settle(%{finish: {:pending, :event}}, :ok) ==
          {:flush, :event, %{finish: :complete}}
    )

    law(rejected_terminal(),
      expects: FiniteInput.settle(%{finish: {:pending, :event}}, {:error, :busy}) == :failed
    )
  end

  laws "only a finite clip with accepted audio can finish and it drains its queue" do
    law(empty_clip(),
      expects:
        FiniteInput.admission(:awaiting_audio, %{operation: :finish_input}, true) ==
          {:error, :no_audio}
    )

    law(first_backlog(),
      expects: FiniteInput.admission(:awaiting_audio, %{}, false) == {:error, :busy}
    )

    law(backlog(), expects: FiniteInput.admission(:open, %{}, false) == {:error, :busy})

    law(drained(),
      expects: FiniteInput.admission(:open, %{operation: :finish_input}, true) == :ok
    )

    law(raw(), expects: FiniteInput.admission(:raw, %{}, false) == :ok)
  end

  # The channel has matched the allocation and producer. The tests exercise
  # the single-use permit, acknowledgement and busy response with real messages.
  laws "an ordered end marker cannot precede finish or be repeated" do
    law(premature(),
      expects:
        FiniteInput.accept(%{kind: :input_finished}, %{finish: :open, input: nil}) ==
          {:error, :unexpected_terminal}
    )

    law(once(),
      expects:
        FiniteInput.accept(%{kind: :input_finished}, %{finish: :complete}) ==
          {:error, :input_finished}
    )

    law(buffered(),
      expects:
        FiniteInput.accept(%{kind: :input_finished}, %{finish: {:pending, :event}}) ==
          {:error, :input_finished}
    )

    law(retry(), expects: FiniteInput.repeated(%{operation: :finish_input}) == :ok)
    law(no_audio(), expects: FiniteInput.repeated(%{}) == {:error, :input_finished})
  end
end
