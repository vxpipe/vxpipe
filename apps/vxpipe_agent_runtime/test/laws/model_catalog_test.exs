defmodule Vxpipe.AgentRuntime.ModelCatalogLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.AgentRuntime.{ModelCatalog, ProviderSelection}

  @moduletag :laws

  # Snapshot the default packaged catalog with no concurrent refresh.
  # Gateway's isolated VM test checks the actual cold startup order.
  :ok = ModelCatalog.preload()
  @ready LLMDB.epoch()
  @override match?({:ok, _}, ProviderSelection.translate("openai", "gpt-6-luna", %{}, %{}))
  @bundled match?({:ok, _}, ProviderSelection.translate("openai", "gpt-5", %{}, %{}))
  @validated LLMDB.epoch()

  laws "a prepared catalog supports both model sources without another load" do
    law(ready(), expects: @ready > 0)
    law(both_sources(), expects: @override and @bundled)
    law(same_snapshot(), expects: @validated == @ready)
  end
end
