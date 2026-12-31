defmodule Vxpipe.Console.FlowTransferEdgesTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Model one canvas edge relative to a single selection. Valid transfers
  # have distinct endpoints. Entry and its optional fallback are locked.
  def visible?(locked, selection) do
    locked or selection == :none or selection == :source or selection == :target
  end

  def dotted?(locked, selection), do: not locked and selection == :source

  laws "a transfer remains visible from both ends and only its sender shows dots" do
    law(overview(), expects: visible?(false, :none) and not dotted?(false, :none))
    law(sender(), expects: visible?(false, :source) and dotted?(false, :source))
    law(receiver(), expects: visible?(false, :target) and not dotted?(false, :target))
    law(unrelated(), expects: not visible?(false, :other))
  end

  laws "entry routes stay visible and distinct from outgoing transfers" do
    law(entry(selection), expects: visible?(true, selection) and not dotted?(true, selection))
  end

  # Breadth-first traversal visits shortest paths first. Model the editor's
  # choice of Dagre inputs, leaving pixel coordinates to the layout engine.
  def place?(seen, valid), do: valid and not seen

  laws "only the first visit to a valid participant can assign a parent" do
    law(first(), expects: place?(false, true))
    law(shared_or_cycle(), expects: not place?(true, true))
    law(dangling(seen), expects: not place?(seen, false))
  end

  # A browser layout entry includes both its dimensions and its position.
  # The graph supplies membership, even when a late drag event names a
  # deleted participant or the next projection has no new measurements.
  def retain(false, _, _), do: :new
  def retain(true, prior, :none), do: prior
  def retain(true, _, update), do: update

  laws "only uninterrupted membership keeps a card's cached position" do
    law(arranged(), expects: retain(true, :automatic, :none) == :automatic)
    law(dragged(), expects: retain(true, :moved, :none) == :moved)
    law(drag(prior), expects: retain(true, prior, :moved) == :moved)
    law(deleted(prior, update), expects: retain(false, prior, update) == :new)

    law(restored(prior, update),
      expects: retain(true, retain(false, prior, update), :none) == :new
    )
  end

  # Only model the side column with equal-width cards and free margins.
  # Chrome tests the actual path against the measured card rectangles.
  def lane(:forward, true), do: :left
  def lane(:forward, false), do: :direct
  def lane(:return, _), do: :right

  # Entry's output extends 4 pixels. Participant handles extend 14.
  def output_radius(:entry), do: 4
  def output_radius(_), do: 14
  def direction(gap) when gap > 0, do: :forward
  def direction(_), do: :return

  def path(source, gap), do: direction(gap - output_radius(source) - 14)

  laws "a transfer around an intervening card leaves the return lane free" do
    law(past_card(), expects: lane(:forward, true) == :left)
    law(adjacent(), expects: lane(:forward, false) == :direct)
    law(reverse(blocked), expects: lane(:return, blocked) == :right)
    law(overlapping_handles(), expects: path(:agent, 20) == :return)
    law(touching_handles(), expects: path(:agent, 28) == :return)
    law(clear_handles(), expects: path(:agent, 29) == :forward)
    law(entry_handles(), expects: path(:entry, 20) == :forward)
  end

  # A zero-based index chooses a fraction of the open gap. Model it as
  # numerator and denominator so the ordering does not depend on pixels.
  def track(index, count), do: {index + 1, count + 1}

  laws "transfers in either direction use distinct positions inside a shared gap" do
    law(one(), expects: track(0, 1) == {1, 2})
    law(first_track(), expects: track(0, 2) == {1, 3})
    law(second_track(), expects: track(1, 2) == {2, 3})
    law(distinct(), expects: track(0, 2) != track(1, 2))
  end

  # Model the label decision after looking for a free bend. A movable
  # label has a path to another free bend. Vitest checks the graph search.
  # Distances are absolute centre separations in canvas pixels.
  def bend(dx, dy) when dx < 48 and dy < 20, do: :reserved
  def bend(_, _), do: :free

  # Label backgrounds vary when the call has a backup or an agent is selected.
  def label_width(:backup), do: 76
  def label_width(:incoming), do: 50
  def label_width(_), do: 48
  def side_by_side?(a, b, dx), do: label_width(a) + label_width(b) <= 2 * dx

  laws "label clearance accounts for the displayed text" do
    law(backup_covered(), expects: not side_by_side?(:transfer, :backup, 55))
    law(backup_clear(), expects: side_by_side?(:transfer, :backup, 62))
    law(incoming_covered(), expects: not side_by_side?(:incoming, :incoming, 48))
    law(incoming_clear(), expects: side_by_side?(:incoming, :incoming, 50))
  end

  # Distances from the label centre to the nearest point of a card.
  def card_space(dx, dy) when dx < 24 and dy < 10, do: :reserved
  def card_space(_, _), do: :free

  # After routing, a transfer can still share space with a different
  # gap. Check the current rectangle and any proposed replacement.
  def move?(:reserved, :free), do: true
  def move?(_, _), do: false

  laws "only move a covered label to an unoccupied position" do
    law(covered(), expects: move?(bend(0, 0), :free))
    law(nearby(), expects: move?(bend(10, 4), :free))
    law(clear(other), expects: not move?(bend(100, 0), other))
    law(adjacent_rows(), expects: not move?(:reserved, bend(13, 2)))
    law(covered_by_card(), expects: move?(card_space(0, 0), :free))
    law(near_card(), expects: not move?(:reserved, card_space(23, 9)))
    law(clear_of_card(), expects: move?(:reserved, card_space(24, 0)))
  end

  def label(:free, _, _), do: :source
  def label(_, :free, _), do: :target
  def label(_, _, :movable), do: :reassign
  def label(_, _, :full), do: :middle

  # The 80px column gap leaves 24px either side of the tracks when
  # the 44px overview label needs to sit on a vertical segment.
  def span(:middle), do: 32
  def span(_), do: 80

  # Absolute distance from the midpoint must fit on the straight part.
  # Clearance is the distance to the nearest label in the same gap.
  def fits?(distance, room, clearance), do: distance <= room and clearance >= 20

  laws "a shared gap uses a free bend before placing a label between cards" do
    law(sender_bend(target, path), expects: label(:free, target, path) == :source)
    law(receiver_bend(path), expects: label(:taken, :free, path) == :target)
    law(outgoing_branch(), expects: label(bend(7, 2), :free, :full) == :target)
    law(incoming_branch(), expects: label(:taken, bend(7, 2), :full) == :middle)
    law(distant_branch(), expects: label(bend(7, 300), :free, :full) == :source)
    law(opposite_side(), expects: label(bend(100, 2), :free, :full) == :source)
    law(shared_ends(), expects: label(:taken, :taken, :movable) == :reassign)
    law(no_free_bend(), expects: label(:taken, :taken, :full) == :middle)
    law(label_room(), expects: span(label(:taken, :taken, :full)) + 44 <= 80)
    law(occupied_middle(), expects: not fits?(0, 100, 0))
    law(above_or_below(), expects: fits?(20, 100, 20))
    law(on_curve(), expects: not fits?(20, 19, 20))
    law(full_width(), expects: span(label(:taken, :taken, :movable)) == 80)
  end
end
