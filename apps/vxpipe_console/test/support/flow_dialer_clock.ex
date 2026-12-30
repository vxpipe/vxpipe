defmodule Vxpipe.Console.Test.FlowDialerClock do
  @moduledoc """
  Set the age of a newly reserved run before it is handed to the owner.
  All processes then use real clocks and the same stored one-hour interval.
  """
  @behaviour Vxpipe.Calls.Dialer.Repository
  alias Vxpipe.Calls.Dialer.Run
  alias Vxpipe.Persistence.Dialer.Store
  alias Vxpipe.Persistence.Schema.DialerRun

  def issue({repo, _}, scope, draft, now), do: Store.issue(repo, scope, draft, now)
  def fetch({repo, _}, scope, id, clock), do: Store.fetch(repo, scope, id, clock)

  def reserve({repo, left}, scope, id, owner, clock, verify) do
    with {:ok, _, :new} <- Store.reserve(repo, scope, id, owner, clock, verify) do
      now = clock.()
      created_at = DateTime.add(now, left - 3600, :second)
      expires_at = Run.deadline(created_at)

      row =
        repo.get!(DialerRun, id)
        |> Ecto.Changeset.change(
          created_at: created_at,
          prepared_until: Run.preparation(created_at),
          expires_at: expires_at,
          lease_until: Run.lease(now, expires_at)
        )
        |> repo.update!()

      {:ok, DialerRun.project(row), :new}
    end
  end

  def activate({repo, _}, run, room, incarnation, clock, verify),
    do: Store.activate(repo, run, room, incarnation, clock, verify)

  def replace_reviews({repo, _}, scope, run, clock, verify),
    do: Store.replace_reviews(repo, scope, run, clock, verify)

  def renew({repo, _}, scope, id, clock, verify),
    do: Store.renew(repo, scope, id, clock, verify)

  def stop({repo, _}, scope, id, reason, clock, verify),
    do: Store.stop(repo, scope, id, reason, clock, verify)

  def finish({repo, _}, run, reason, clock), do: Store.finish(repo, run, reason, clock)
  def abandoned({repo, _}, now, limit), do: Store.abandoned(repo, now, limit)
  def next_expiration({repo, _}), do: Store.next_expiration(repo)
  def purge({repo, _}, now, limit), do: Store.purge(repo, now, limit)
end
