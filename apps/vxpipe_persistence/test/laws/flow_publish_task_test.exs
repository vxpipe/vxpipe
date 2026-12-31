defmodule Vxpipe.Persistence.FlowPublishTaskLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Persistence.CLI
  @moduletag :laws

  # Snapshot the rendered exception at the Mix boundary. The runtime case
  # covers revalidation from storage and verifies that the live version stays put.
  @issue %{
    "code" => "missing_model_selection",
    "details" => %{
      "path" => ["defaults", "capabilities", "speech_to_text"],
      "internal" => "private-value"
    }
  }
  @opening %{
    "code" => "opening_model_conflict",
    "details" => %{"path" => ["participants", "__entry__", "opening"]}
  }
  @failures (for error <- [{:flow_not_publishable, [@issue, @opening]}, {:other, [@issue]}] do
               try do
                 CLI.unwrap!({:error, error})
               rescue
                 error in Mix.Error -> error.message
               end
             end)
  @expected [
    {"missing_model_selection", ["defaults", "capabilities", "speech_to_text"]},
    {"opening_model_conflict", ["participants", "__entry__", "opening"]}
  ]
  @rendered hd(@failures)
            |> String.replace_prefix("Vxpipe operation failed: flow_not_publishable ", "")
            |> JSON.decode!()
            |> Map.fetch!("validation_errors")
            |> Enum.map(&{&1["code"], &1["path"]})
  @preserved @rendered == @expected
  @private Enum.all?(@failures, &(not String.contains?(&1, "private-value")))
  @other List.last(@failures) == "Vxpipe operation failed: other"

  laws "only projected publication issues reach the command line" do
    law(all_issues(), expects: @preserved)
    law(internal_details(), expects: @private)
    law(other_errors(), expects: @other)
  end
end
