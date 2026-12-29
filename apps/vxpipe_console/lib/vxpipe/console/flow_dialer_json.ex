defmodule Vxpipe.Console.FlowDialerJSON do
  @moduledoc "Browser-visible control state and permitted inspection data for one editor."

  alias Vxpipe.Calls.Dialer.Run
  alias Vxpipe.Calls.FlowErrors
  alias Vxpipe.Console.CallInspectionPresenter

  def render(%Run{} = run) do
    %{
      request_id: run.id,
      binding: if(run.state == :prepared, do: comparison_tag(run.draft)),
      run_id: run.run_id,
      state: run.state,
      media_confirmed: run.media_confirmed,
      reason: run.reason,
      server_time: DateTime.utc_now(),
      prepared_until: run.prepared_until,
      created_at: run.created_at,
      expires_at: run.expires_at,
      lease_until: run.lease_until,
      revision: run.draft.revision,
      max_duration_ms: run.draft.max_duration_ms,
      caller_number: run.draft.caller_number
    }
  end

  def render(%{run: run, media: media, ready: ready, activation_id: menu}),
    do: Map.merge(render(run), %{media: media, ready: ready, activation_id: menu})

  def render(%ExWebRTC.SessionDescription{type: :answer, sdp: sdp}),
    do: %{type: "answer", sdp: sdp}

  def render(%{status: _} = key), do: Map.take(key, [:status, :reason])

  def render(%{inspection: view, cursor: cursor, expires_at: expiry}) do
    %{
      run_id: view.call.id,
      server_time: DateTime.utc_now(),
      expires_at: expiry,
      cursor: cursor,
      revision: view.revision,
      latest_fact_sequence: view.latest_fact_sequence,
      latest_variable_revision: view.call.latest_variable_revision,
      dropped: view.dropped,
      rejected: view.rejected,
      snapshot: CallInspectionPresenter.present_dialer(view)
    }
  end

  # Stable only for the same editor login, revision, effective services and
  # limits. This value confers no authority. The server rechecks the full draft.
  defp comparison_tag(draft) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(draft, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end

  def error(:forbidden), do: {403, %{code: :forbidden}}

  def error(reason) when reason in [:not_found, :unknown_key, :flow_not_found],
    do: {404, %{code: :not_found}}

  def error(reason) when reason in [:invalid_request, :invalid_keypad_input, :invalid_offer],
    do: {400, %{code: reason}}

  def error(reason)
      when reason in [
             :stale_revision,
             :stale_bindings,
             :lease_expired,
             :cancelled,
             :not_connected,
             :in_progress,
             :owner_lost,
             :already_claimed,
             :conflicting_key,
             :old_sequence
           ],
      do: {409, %{code: reason}}

  def error(reason)
      when reason in [
             :web_staff_unsupported,
             :outgoing_unsupported,
             :invalid_draft,
             :media_failed
           ],
      do: {422, %{code: reason}}

  def error(%Vxpipe.CallEngine.Error{} = error), do: FlowErrors.response(error)
  def error(_), do: {503, %{code: :dialer_unavailable}}
end
