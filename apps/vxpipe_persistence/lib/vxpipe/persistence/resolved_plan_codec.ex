defmodule Vxpipe.Persistence.ResolvedPlanCodec do
  @moduledoc false

  alias Vxpipe.CallEngine.{Flow, ResolvedCallPlan}
  alias Vxpipe.Calls.TelephonyPlanEncoding

  @spec encode(ResolvedCallPlan.t()) :: binary()
  def encode(%ResolvedCallPlan{} = plan), do: TelephonyPlanEncoding.encode(plan)

  @spec decode(binary()) :: {:ok, ResolvedCallPlan.t()} | {:error, :invalid_stored_call_plan}
  def decode(encoded) when is_binary(encoded) do
    ResolvedCallPlan.ensure_data_loaded!()
    Code.ensure_loaded!(TelephonyPlanEncoding)

    with %ResolvedCallPlan{schema_version: version} = plan <-
           :erlang.binary_to_term(encoded, [:safe]),
         true <- Flow.supported_schema_version?(version),
         %{participants: participants} when is_map(participants) or is_nil(participants) <- plan,
         true <- TelephonyPlanEncoding.transcript_encoding?(plan),
         %{origin: nil} = plan <- TelephonyPlanEncoding.upgrade(plan),
         true <- current_fields?(plan),
         true <- ResolvedCallPlan.TranscriptSources.valid?(plan, :stored) do
      {:ok, plan}
    else
      _invalid -> {:error, :invalid_stored_call_plan}
    end
  rescue
    # Trusted module names alone do not ensure that an old or malformed
    # participant or its nested options support the expected operations.
    _error in [ArgumentError, BadMapError, KeyError, FunctionClauseError, Protocol.UndefinedError] ->
      {:error, :invalid_stored_call_plan}
  end

  defp current_fields?(%module{} = value) do
    ResolvedCallPlan.data_module?(module) and function_exported?(module, :__struct__, 0) and
      same_fields?(value, module.__struct__()) and current_entries?(value)
  end

  defp current_fields?(value) when is_map(value), do: current_entries?(value)

  defp current_fields?([head | tail]),
    do: is_list(tail) and current_fields?(head) and current_fields?(tail)

  defp current_fields?(value) when is_tuple(value), do: current_fields?(Tuple.to_list(value))
  defp current_fields?(_value), do: true

  defp same_fields?(value, template) do
    map_size(value) == map_size(template) and
      Enum.all?(Map.keys(template), &Map.has_key?(value, &1))
  end

  defp current_entries?(map) do
    Enum.all?(Map.to_list(map), fn {key, value} ->
      current_fields?(key) and current_fields?(value)
    end)
  end
end
