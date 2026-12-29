defmodule Vxpipe.CallEngine.Speech.STSControl do
  @moduledoc """
  Provider controls that can overlap a synchronous event from the same provider.

  The channel authorizes each command and remains free to accept provider
  events while a supervised task waits for the provider. The channel owns
  the reply so it can also settle a pending call before shutting down.
  """

  alias Vxpipe.CallEngine.Speech.{Allocation, SessionTree}

  def dispatch(
        %{consumer: consumer, descriptor: %{kind: :sts, hold: :mute}, producer: provider} = state,
        {:set_input_hold, held?},
        {consumer, _} = from,
        deadline
      )
      when is_boolean(held?) and is_pid(provider) do
    module = state.module
    submit(state, from, deadline, fn -> module.set_input_hold(provider, held?) end)
  end

  def dispatch(
        %{
          consumer: consumer,
          descriptor: %{kind: :sts, continuity: :history_reseed},
          producer: provider
        } = state,
        {:append_history, {role, text} = entry},
        {consumer, _} = from,
        deadline
      )
      when role in [:caller, :agent] and is_binary(text) and is_pid(provider) do
    module = state.module
    submit(state, from, deadline, fn -> module.append_history(provider, entry) end)
  end

  def dispatch(state, _command, _from, _deadline),
    do: {:reply, {:error, :unsupported_operation}, state}

  # Only the synchronous consumer can issue controls. After a timeout a new
  # command replaces the old one, so match the entire call tag on completion.
  def complete(%{control_from: from} = state, from, result) when not is_nil(from) do
    GenServer.reply(from, result)
    %{state | control_from: nil}
  end

  def complete(state, _from, _result), do: state

  def failed(state), do: complete(state, state.control_from, {:error, :session_failed})

  defp submit(%{allocation: allocation} = state, from, deadline, callback) do
    channel = self()

    case Task.Supervisor.start_child(SessionTree.commands(allocation), fn ->
           result = run(allocation, deadline, callback)
           GenServer.cast(channel, {:sts_control_result, from, result})
         end) do
      {:ok, _task} -> {:noreply, %{state | control_from: from}}
      _error -> {:reply, {:error, :session_failed}, state}
    end
  catch
    :exit, _reason -> {:reply, {:error, :session_failed}, state}
  end

  defp run(allocation, deadline, callback) do
    with :ok <-
           admit(Allocation.valid?(allocation), System.monotonic_time(:millisecond), deadline),
         do: callback.()
  catch
    _, _ -> {:error, :session_failed}
  end

  @doc false
  def admit(false, _now, _deadline), do: {:error, :closed}
  def admit(true, now, deadline) when now >= deadline, do: {:error, :command_timeout}
  def admit(true, _now, _deadline), do: :ok
end
