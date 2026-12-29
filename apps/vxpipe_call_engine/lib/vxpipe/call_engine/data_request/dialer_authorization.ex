defmodule Vxpipe.CallEngine.DataRequest.DialerAuthorization do
  @moduledoc """
  A private callback carries the earliest of its request, lease and retention
  deadlines. Its owner supplies an independent, bounded check of the editor
  and run so waiting in a queue cannot preserve permission.
  """

  def check(%{dialer_deadline: deadline} = request) do
    with verify when is_function(verify, 0) <- Map.get(request, :dialer_check),
         true <- DateTime.before?(DateTime.utc_now(), deadline) do
      result = verify.()
      outcome(result, DateTime.before?(DateTime.utc_now(), deadline))
    else
      _ -> {:error, :expired}
    end
  catch
    _, _ -> {:error, :unavailable}
  end

  def check(_ordinary), do: :ok

  @doc false
  def outcome(:ok, true), do: :ok
  def outcome({:error, :unavailable}, _), do: {:error, :unavailable}
  def outcome(_, _), do: {:error, :expired}
end
