defmodule Vxpipe.Calls.Dialer.Run do
  @moduledoc """
  A server-issued attempt becomes a private run only on a successful reservation.
  Its client lease and hard lifetime have different clocks. Neither can be revived.
  """
  @derive {Inspect, only: [:state, :created_at, :expires_at, :reason]}
  @enforce_keys [:id, :draft, :state, :prepared_until, :expires_at]
  defstruct @enforce_keys ++
              [
                :run_id,
                :owner,
                :room_id,
                :incarnation_id,
                :created_at,
                :lease_until,
                :reason,
                :ended_at,
                media_confirmed: false
              ]

  @type t :: %__MODULE__{}

  @preparation_seconds 90
  @lease_seconds 45
  @lifetime_seconds 3600
  @holding [:starting, :active, :stopping]
  @reasons [
    :hangup,
    :cancelled,
    :media_failed,
    :disconnected,
    :remote_ended,
    :no_key_pressed,
    :limit,
    :revoked,
    :abandoned,
    :failed,
    :owner_lost,
    :expired,
    :stale_revision,
    :stale_bindings,
    :invalid_draft,
    :preview_in_progress,
    :unavailable,
    :connection_timeout
  ]
  def holding, do: @holding
  def reasons, do: @reasons

  def preparation(now), do: DateTime.add(now, @preparation_seconds, :second)
  def deadline(now), do: DateTime.add(now, @lifetime_seconds, :second)

  def lease(now, deadline),
    do: Enum.min([DateTime.add(now, @lease_seconds, :second), deadline], DateTime)

  def usable?(state, leased, unexpired),
    do: state in [:starting, :active] and leased and unexpired

  def live?(run, now),
    do:
      usable?(
        run.state,
        not is_nil(run.lease_until) and DateTime.before?(now, run.lease_until),
        DateTime.before?(now, run.expires_at)
      )
end
