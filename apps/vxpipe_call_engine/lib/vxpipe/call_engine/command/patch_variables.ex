defmodule Vxpipe.CallEngine.Command.PatchVariables do
  @moduledoc "Private write from an authenticated machine, scoped to one live call."
  @derive {Inspect, only: []}
  @enforce_keys [:principal, :id, :values, :deadline]
  defstruct @enforce_keys

  def new(principal, id, values) do
    %__MODULE__{
      principal: principal,
      id: id,
      values: values,
      deadline: System.monotonic_time(:millisecond) + 4500
    }
  end

  def current(%__MODULE__{deadline: deadline, principal: principal}) do
    if is_integer(deadline) and System.monotonic_time(:millisecond) < deadline,
      do: check_run(principal),
      else: {:error, :unavailable}
  end

  defp check_run(%{dialer_deadline: until}) do
    if DateTime.before?(DateTime.utc_now(), until), do: :ok, else: {:error, :expired}
  end

  defp check_run(_), do: :ok
end
