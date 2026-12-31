defmodule Vxpipe.Calls.FlowPublicationTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Calls.FlowPublication

  @legacy %{transcript_policy: nil, transcript_sources: nil}
  @selected %{
    transcript_policy: "selected",
    transcript_sources: %{
      "entry_caller" => "caller",
      "caller" => "human_stt",
      "outputs" => %{"assistant" => "sts"}
    }
  }

  test "publishing an unchanged source pins independent agent audio once" do
    speech = %{"provider" => "google", "model" => "test-input-only"}
    stt = %{"provider" => "morse_code", "model" => "morse"}

    source =
      live_three()
      |> put_in(["defaults", "capabilities", "speech_to_speech"], speech)
      |> put_in(["participants", "assistant", "capabilities"], %{"speech_to_text" => stt})

    event = put_in(@selected, [:transcript_sources, "outputs", "assistant"], "agent_stt")
    assert {:publish, ^event} = FlowPublication.decide(source, nil, nil, :selected)
    assert {:publish, ^event} = FlowPublication.decide(source, source, @legacy, :selected)
    assert {:publish, ^event} = FlowPublication.decide(source, source, @selected, :selected)
    assert :unchanged = FlowPublication.decide(source, source, event, :selected)

    cleared = update_in(source, ["participants", "assistant"], &Map.delete(&1, "capabilities"))

    disabled = put_in(event, [:transcript_sources, "outputs", "assistant"], "none")
    assert {:publish, ^disabled} = FlowPublication.decide(cleared, source, event, :selected)
    assert :unchanged = FlowPublication.decide(cleared, cleared, disabled, :selected)

    assert {:error, :publication_downgrade} =
             FlowPublication.decide(cleared, source, event, :legacy)
  end

  test "a selected caller changes the live behavior once for identical Live 3 JSON" do
    flow = live_three()
    assert :selected = FlowPublication.current()
    assert {:publish, @legacy} = FlowPublication.decide(flow, nil, nil, :legacy)
    assert :unchanged = FlowPublication.decide(flow, flow, @legacy, :legacy)
    assert {:publish, @selected} = FlowPublication.decide(flow, flow, @legacy, :selected)
    assert :unchanged = FlowPublication.decide(flow, flow, @selected, :selected)
    assert :unchanged = FlowPublication.decide(flow, flow, @selected, :legacy)
    changed = put_in(flow, ["participants", "assistant", "prompt"], "Another instruction")

    assert {:error, :publication_downgrade} =
             FlowPublication.decide(changed, flow, @selected, :legacy)

    assert {:publish, @selected} = FlowPublication.decide(changed, flow, @selected, :selected)
  end

  test "embedded choices are checked even on an identical source" do
    flow = live_three()
    previous = put_in(@selected, [:transcript_sources, "caller"], "sts")
    assert {:publish, @selected} = FlowPublication.decide(flow, flow, previous, :selected)

    assert {:error, :publication_downgrade} =
             FlowPublication.decide(flow, flow, previous, :legacy)

    for event <- [
          nil,
          %{},
          %{@legacy | transcript_policy: "selected"},
          %{@legacy | transcript_sources: %{}},
          %{@selected | transcript_policy: "future"}
        ],
        writer <- [:legacy, :selected] do
      assert {:error, :invalid_publication} = FlowPublication.decide(flow, flow, event, writer)
    end
  end

  test "a source edit cannot replace an unrecognized publication policy" do
    flow = live_three()
    changed = put_in(flow, ["participants", "assistant", "prompt"], "Another instruction")
    future = %{@selected | transcript_policy: "future"}

    for writer <- [:legacy, :selected] do
      assert {:error, :invalid_publication} =
               FlowPublication.decide(changed, flow, future, writer)
    end
  end

  test "legacy aliases and policy labels alone cannot change published behavior" do
    flow = live_three()
    native = update_in(flow, ["defaults", "capabilities"], &Map.delete(&1, "speech_to_text"))
    assert :unchanged = FlowPublication.decide(native, native, @legacy, :selected)

    llm_alias =
      update_in(native, ["defaults", "capabilities"], fn caps ->
        {model, fields} = Map.pop!(caps, "llm")
        Map.put(fields, "model_inference", model)
      end)

    assert :unchanged = FlowPublication.decide(native, llm_alias, @legacy, :selected)

    morse =
      put_in(flow, ["defaults", "capabilities", "speech_to_speech"], %{
        "provider" => "morse_code",
        "model" => "morse"
      })

    alias_source =
      put_in(morse, ["defaults", "capabilities", "speech_to_speech", "provider"], "morse")

    assert :unchanged = FlowPublication.decide(morse, alias_source, @legacy, :selected)
    assert :unchanged = FlowPublication.decide(flow, flow, @legacy, :legacy)
    assert :unchanged = FlowPublication.decide(%{}, %{}, @legacy, :legacy)
  end

  test "selected publication refuses to record missing sources" do
    missing =
      update_in(live_three(), ["defaults", "capabilities"], &Map.delete(&1, "speech_to_speech"))

    assert {:error, :invalid_transcript_sources} =
             FlowPublication.decide(missing, nil, nil, :selected)
  end

  defp live_three do
    %{
      "schema_version" => "20261128.01",
      "name" => "Example",
      "incoming_call" => %{"caller" => "caller", "handled_by" => "assistant"},
      "defaults" => %{
        "model_type" => "speech_to_speech",
        "capabilities" => %{
          "speech_to_text" => %{"provider" => "morse_code", "model" => "morse"},
          "llm" => %{"provider" => "fixture", "model" => "test"},
          "speech_to_speech" => %{
            "provider" => "fish_audio",
            "model" => "live-3",
            "options" => %{"voice" => "1c8ce946e6c847e6a3b32a88cce2a1e4"}
          }
        }
      },
      "participants" => %{
        "caller" => %{
          "type" => "human",
          "connection" => %{"service" => "web", "mode" => "receive", "admission" => "start_call"}
        },
        "assistant" => %{"type" => "agent", "prompt" => "Help."}
      }
    }
  end
end
