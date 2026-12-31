defmodule Vxpipe.Calls.Dialer.Control do
  @moduledoc """
  Reauthorize the editor against its original login on every operation.
  Browser requests cannot establish a second identity or choose an owner.
  Only teardown by the server can proceed after access has been revoked.
  """
  alias Vxpipe.Calls.Dialer.{Draft, Run, Scope, Sweeper}
  alias Vxpipe.Calls.Repositories
  alias Vxpipe.Identity.Principal

  @callback current(term(), %Scope{}) :: {:ok, Principal.t()} | {:error, atom()}

  def current(%Scope{user_id: user, session_id: session} = scope, options) do
    with {:ok, %Principal{user_public_id: ^user, session_public_id: ^session} = actor} <-
           invoke(options, :dialer_authority, :current, [scope]),
         :ok <- Draft.authorize(actor, scope.tenant_key) do
      {:ok, actor}
    else
      {:error, :unavailable} = error -> error
      _ -> {:error, :forbidden}
    end
  end

  def prepare(scope, options) do
    with {:ok, actor} <- current(scope, options),
         {:ok, draft} <- check(actor, scope, options),
         {:ok, run} <- store(options, :issue, [scope, draft, DateTime.utc_now()]) do
      Sweeper.schedule(run.expires_at)
      {:ok, run}
    end
  end

  def reserve(scope, id, options) do
    verify = fn attempt ->
      with {:ok, actor} <- current(scope, options),
           do: revalidate(attempt, actor, scope, options)
    end

    with {:ok, run, kind} <-
           store(options, :reserve, [
             scope,
             id,
             Atom.to_string(node()),
             &DateTime.utc_now/0,
             verify
           ]) do
      if kind == :new, do: Sweeper.schedule(run.expires_at)
      {:ok, run, kind}
    end
  end

  # Only an unconsumed request evaluates the current draft. An acknowledged
  # or lost-response retry always returns the original terminal/live result.
  defp revalidate(%{state: :prepared, draft: draft}, actor, scope, options),
    do: confirm_draft(draft, actor, scope, options)

  defp revalidate(_, _, _, _), do: :ok

  defp confirm_draft(draft, actor, scope, options) do
    case check(actor, scope, options) do
      {:ok, ^draft} -> :ok
      {:ok, _} -> {:error, :stale_bindings}
      error -> error
    end
  end

  defp check(actor, scope, options) do
    Draft.check(
      actor,
      scope.tenant_key,
      scope.flow_id,
      scope.revision,
      options,
      verify(scope, options)
    )
  end

  def build(scope, run, options) do
    with {:ok, actor} <- starting(scope, run, options) do
      Draft.build(
        actor,
        run.draft,
        Keyword.put(options, :call_id_generator, fn -> run.run_id end),
        verify(scope, options)
      )
    end
  end

  def activate(scope, run, room, incarnation, options) do
    with {:ok, _} <- starting(scope, run, options) do
      verify = fn attempt ->
        with {:ok, actor} <- current(scope, options),
             do: confirm_draft(attempt.draft, actor, scope, options)
      end

      store(options, :activate, [run, room, incarnation, &DateTime.utc_now/0, verify])
    end
  end

  defp starting(scope, run, options) do
    with {:ok, actor} <- current(scope, options),
         {:ok, latest} <- read(scope, run.id, options),
         true <-
           can_open?(
             latest.state,
             Run.live?(latest, DateTime.utc_now()),
             latest.run_id == run.run_id
           ),
         true <- latest.draft == run.draft and latest.owner == Atom.to_string(node()) do
      {:ok, actor}
    else
      false -> {:error, :cancelled}
      error -> error
    end
  end

  @doc false
  def can_open?(state, live, same_run), do: state == :starting and live and same_run

  def fetch(scope, id, options) do
    with {:ok, _} <- current(scope, options), do: read(scope, id, options)
  end

  defp read(scope, id, options), do: store(options, :fetch, [scope, id, &DateTime.utc_now/0])

  @doc false
  def replace_reviews(scope, run, options),
    do:
      store(options, :replace_reviews, [scope, run, &DateTime.utc_now/0, verify(scope, options)])

  def renew(scope, id, options),
    do: store(options, :renew, [scope, id, &DateTime.utc_now/0, verify(scope, options)])

  def stop(scope, id, reason, options) when reason in [:hangup, :cancelled],
    do: store(options, :stop, [scope, id, reason, &DateTime.utc_now/0, verify(scope, options)])

  def leave(scope, id, reason, options) when reason in [:hangup, :cancelled],
    do:
      store(options, :stop, [
        scope,
        id,
        {:leave, reason},
        &DateTime.utc_now/0,
        verify(scope, options)
      ])

  defp verify(scope, options) do
    fn _attempt -> with {:ok, _} <- current(scope, options), do: :ok end
  end

  @doc false
  def withdraw(scope, id, reason, options),
    do: store(options, :stop, [scope, id, reason, &DateTime.utc_now/0, fn _ -> :ok end])

  @doc false
  def finish(run, reason, options),
    do: store(options, :finish, [run, reason, &DateTime.utc_now/0])

  defp store(options, function, args), do: invoke(options, :dialer_repository, function, args)

  defp invoke(options, port, function, args) do
    case Repositories.fetch(options, port) do
      {:ok, adapter} -> Repositories.call(adapter, function, args)
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end
end
