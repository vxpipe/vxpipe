defmodule Vxpipe.Identity.TestMorseDiagnostics do
  @moduledoc "Opt in to MorseCode discovery for a synchronous test."

  def enable do
    previous = Application.fetch_env(:vxpipe_identity, :dependencies)
    deps = Application.get_env(:vxpipe_identity, :dependencies, %{})

    ExUnit.Callbacks.on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:vxpipe_identity, :dependencies, value)
        :error -> Application.delete_env(:vxpipe_identity, :dependencies)
      end
    end)

    Application.put_env(
      :vxpipe_identity,
      :dependencies,
      Map.put(deps, :diagnostics_settings, __MODULE__)
    )
  end

  def snapshot, do: {:ok, %{enabled: false, morse_provider_enabled: true}}
end
