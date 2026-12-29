defmodule Vxpipe.CallEngine.Speech.RecognitionWindows do
  @moduledoc """
  Disjoint half-open audio intervals for one live allocation. Concurrent turns
  may finalize out of order. Only the adjacent entries can overlap a new window.
  The decoder checks numeric bounds. No transcript or request ID is retained.
  """
  alias Vxpipe.CallEngine.Speech.STTTurnStart

  def new, do: :gb_trees.empty()

  def add(tree, {first, last}) when first == last, do: {:ok, tree}

  def add(tree, {first, last}) do
    previous =
      case :gb_trees.smaller(first, tree) do
        :none -> nil
        {_, stop} -> stop
      end

    following =
      case :gb_trees.larger(first, tree) do
        :none -> nil
        {start, _} -> start
      end

    if not :gb_trees.is_defined(first, tree) and fits?(previous, first, last, following) do
      {:ok, compact(:gb_trees.insert(first, last, tree))}
    else
      :unmeasured
    end
  end

  # Stay bounded even if the local endpoint uses the same allocation for
  # thousands of turns. Treat gaps before the retained history as unknown
  # rather than permitting an old replay to become new evidence.
  defp compact(tree) do
    if :gb_trees.size(tree) > STTTurnStart.max_retired() do
      {_, _, tail} = :gb_trees.take_smallest(tree)
      {_, stop, tail} = :gb_trees.take_smallest(tail)
      :gb_trees.insert(0, stop, tail)
    else
      tree
    end
  end

  @doc false
  def fits?(previous, first, last, following) do
    (is_nil(previous) or previous <= first) and (is_nil(following) or last <= following)
  end
end
