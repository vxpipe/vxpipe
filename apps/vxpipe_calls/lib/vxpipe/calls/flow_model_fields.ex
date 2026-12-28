defmodule Vxpipe.Calls.FlowModelFields do
  @moduledoc false

  alias Vxpipe.CallEngine.Flow.Capabilities

  def project(source) do
    case canonical(source) do
      {:ok, canonical} -> canonical
      {:error, _} -> source
    end
  end

  def errors(issues), do: Enum.map(issues, &issue/1)

  defp issue(%{"details" => %{"path" => path} = details} = error) do
    case path do
      ["defaults", "capabilities", "model_inference" | rest] ->
        update_issue(error, details, ["defaults", "capabilities", "llm" | rest])

      ["participants", key, "capabilities", "model_inference" | rest] ->
        update_issue(error, details, ["participants", key, "capabilities", "llm" | rest])

      _ ->
        error
    end
  end

  defp issue(error), do: error

  defp update_issue(error, details, path) do
    details = Map.put(details, "path", path)

    case error do
      %{
        "code" => "missing_model_selection",
        "details" => %{"consumer" => owner, "purpose" => "agent_reply"}
      }
      when is_binary(owner) ->
        %{
          error
          | "details" => Map.put(details, "reason", "#{owner} requires llm for agent replies.")
        }

      _ ->
        %{error | "details" => details}
    end
  end

  def canonical(source) do
    with {:ok, source} <- update_owner(source, :defaults, ["defaults"]),
         {:ok, source} <- update_owner(source, "defaults", ["defaults"]),
         {:ok, source} <- update_agents(source, :participants) do
      update_agents(source, "participants")
    end
  end

  defp update_agents(source, key) do
    case Map.fetch(source, key) do
      {:ok, agents} when is_map(agents) ->
        Enum.reduce_while(Map.keys(agents), {:ok, source}, fn id, {:ok, current} ->
          case update_owner(Map.fetch!(current, key), id, ["participants", id]) do
            {:ok, updated} -> {:cont, {:ok, Map.put(current, key, updated)}}
            error -> {:halt, error}
          end
        end)

      _ ->
        {:ok, source}
    end
  end

  defp update_owner(container, key, path) do
    case Map.fetch(container, key) do
      {:ok, owner} when is_map(owner) ->
        with {:ok, owner} <- update_fields(owner, :capabilities, path),
             {:ok, owner} <- update_fields(owner, "capabilities", path) do
          {:ok, Map.put(container, key, owner)}
        end

      _ ->
        {:ok, container}
    end
  end

  defp update_fields(owner, key, path) do
    case Map.fetch(owner, key) do
      {:ok, fields} ->
        with {:ok, fields} <- Capabilities.canonical(fields, path ++ ["capabilities"]) do
          {:ok, Map.put(owner, key, fields)}
        end

      :error ->
        {:ok, owner}
    end
  end
end
