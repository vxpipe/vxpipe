defmodule Vxpipe.CallEngine.Speech.Realtime.RealtimeTools do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.Event

  def accept(state, token, response, id, name, arguments) do
    cond do
      MapSet.member?(response.tool_ids, id) ->
        {:ok, state}

      MapSet.member?(state.tool_history, id) ->
        {:error, :reused_call_id}

      MapSet.size(state.tool_history) >= 4096 ->
        {:error, :tool_overflow}

      response.done? or not is_nil(response.fixed) ->
        {:error, :invalid_tool}

      map_size(state.tools) >= 16 or MapSet.size(response.tool_ids) >= 16 ->
        {:error, :tool_overflow}

      true ->
        ref = make_ref()

        with :ok <-
               Event.emit(state.channel, :tool_call,
                 call_ref: ref,
                 turn_ref: response.turn,
                 response_context: response.context,
                 tool_name: name,
                 arguments: arguments
               ) do
          response = %{response | had_tools?: true, tool_ids: MapSet.put(response.tool_ids, id)}

          {:ok,
           %{
             state
             | responses: Map.put(state.responses, token, response),
               tool_history: remember(state, id),
               tools: Map.put(state.tools, ref, %{id: id, token: token})
           }}
        end
    end
  end

  defp remember(state, id) do
    if state.codec.automatic_continuation?(),
      do: MapSet.put(state.tool_history, id),
      else: state.tool_history
  end
end
