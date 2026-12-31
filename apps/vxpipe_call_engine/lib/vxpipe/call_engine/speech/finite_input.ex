defmodule Vxpipe.CallEngine.Speech.FiniteInput do
  @moduledoc """
  Orders a finite recognizer's end marker with the input worker's reply.
  A provider may emit synchronously inside finish_input/1. Keep that event
  out of the delivery queue until the worker confirms acceptance.
  """

  def new(nil), do: :raw
  def new(_deadline), do: :awaiting_audio

  # A finite worker can produce several partials per accepted chunk. Drain
  # all outstanding events before submitting the next chunk or finish.
  def admission(:awaiting_audio, %{operation: :finish_input}, _), do: {:error, :no_audio}
  def admission(phase, _, false) when phase in [:awaiting_audio, :open], do: {:error, :busy}
  def admission(_, _, _), do: :ok

  # A first push can still be refused. A final held until acceptance
  # cannot be delivered by the failure drain after the producer dies.
  def drainable?(phase), do: phase != :holding_final

  def repeated(%{operation: :finish_input}), do: :ok
  def repeated(_command), do: {:error, :input_finished}

  def accept(_event, %{finish: :complete}), do: {:error, :input_finished}
  def accept(_event, %{finish: {:pending, _}}), do: {:error, :input_finished}

  # A provider may emit inside the first push. The queue stays blocked until
  # the input worker confirms that it accepted the audio.
  def accept(
        %{kind: :turn_ended} = event,
        %{finish: :awaiting_audio, input: %{claimed?: true}} = state
      ),
      do: {:ok, event, %{state | finish: :holding_final}}

  def accept(%{kind: :turn_ended}, %{finish: :awaiting_audio}),
    do: {:error, :unexpected_final}

  def accept(
        %{kind: :input_finished} = event,
        %{input: %{claimed?: true, command: %{operation: :finish_input}}} = state
      ),
      do: {:stage, %{state | finish: {:pending, event}}}

  def accept(%{kind: :input_finished}, %{input: %{command: %{operation: :finish_input}}}),
    do: {:error, :unexpected_terminal}

  def accept(%{kind: :input_finished} = event, %{finish: :sealed} = state),
    do: {:ok, event, %{state | finish: :complete}}

  def accept(%{kind: :input_finished}, %{finish: phase}) when phase != :raw,
    do: {:error, :unexpected_terminal}

  # Existing raw sessions can still finalize through their own provider.
  def accept(event, state), do: {:ok, event, state}

  def pushed(%{finish: phase} = state, :ok) when phase in [:awaiting_audio, :holding_final],
    do: {:ok, %{state | finish: :open}, :ok}

  def pushed(%{finish: :holding_final}, _), do: :failed
  def pushed(state, result), do: {:ok, state, result}

  def settle(%{finish: {:pending, event}} = state, :ok),
    do: {:flush, event, %{state | finish: :complete}}

  def settle(%{finish: {:pending, _}}, _result), do: :failed
  def settle(state, :ok), do: {:ok, %{state | finish: :sealed}, :ok}
  def settle(state, {:error, :busy} = result), do: {:ok, state, result}
end
