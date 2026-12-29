defmodule Vxpipe.CallEngine.Speech.VoiceSnapshotTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.VoiceCatalog.Snapshot

  @external_resource Path.expand("../../../fixtures/speech/installed.json", __DIR__)
  @inventory @external_resource |> File.read!() |> JSON.decode!()
  @credential ~w(elevenlabs inworld minimax mistral soniox)
  @live ~w(cartesia fish_audio)

  test "only an installed voice offering inherits its declared snapshot scope" do
    for %{"provider" => provider, "capability" => kind, "model" => id} <- @inventory,
        kind in ["tts", "sts"] do
      field = if kind == "tts", do: "text_to_speech", else: "speech_to_speech"
      scope = %{provider: provider, capability: field, model: id}
      expected = policy(provider)
      assert Snapshot.policy(provider) == expected
      assert Snapshot.policy(scope) == expected
      assert Snapshot.policy(%{scope | model: id <> "-unlisted"}) == :static
      assert Snapshot.policy(%{scope | capability: "speech_to_text"}) == :static
    end
  end

  test "a snapshot is never requested for live, static or unknown providers" do
    for provider <- ~w(cartesia fish_audio google sarvam unknown) do
      assert {:error, :invalid_voice_scope} = Snapshot.fetch(provider, %{}, [])
    end
  end

  test "the paged Soniox snapshot requests the exact installed model on each page" do
    owner = self()

    Req.Test.stub(__MODULE__, fn conn ->
      params = Plug.Conn.fetch_query_params(conn).params
      assert params["model"] == "tts-rt-v2"
      send(owner, {:requested, params["cursor"]})
      cursor = if is_nil(params["cursor"]), do: "next", else: nil
      Req.Test.json(conn, %{"voices" => [], "next_page_cursor" => cursor})
    end)

    payload = %{"api_key" => "synthetic-key", "region" => "eu"}
    assert {:ok, []} = Snapshot.fetch("soniox", payload, plug: {Req.Test, __MODULE__})
    assert_received {:requested, nil}
    assert_received {:requested, "next"}
  end

  test "account snapshots reach each selected catalog with its native request and voice ID" do
    cases = [
      {"inworld", "GET", "api.inworld.ai", "/voices/v1/voices", "Ashley",
       %{voices: [%{voiceId: "Ashley", displayName: "Studio", languageCode: "en-US"}]}},
      {"mistral", "GET", "api.mistral.ai", "/v2/audio/voices", "voice_447",
       %{data: [%{type: "preset", slug: "voice_447", name: "Margaret"}]}},
      {"minimax", "POST", "api.minimax.io", "/v1/get_voice", "English_expressive_narrator",
       %{base_resp: %{status_code: 0}, system_voice: [%{voice_id: "English_expressive_narrator"}]}}
    ]

    for {provider, method, host, path, id, response} <- cases do
      plug = fn conn ->
        assert {conn.method, conn.host, conn.request_path} == {method, host, path}
        Req.Test.json(conn, response)
      end

      payload = %{"api_key" => Base.encode64("fixture")}
      assert {:ok, [%{id: ^id}]} = Snapshot.fetch(provider, payload, plug: plug)
    end
  end

  defp policy("rime"), do: {:cached, :public}
  defp policy(provider) when provider in @credential, do: {:cached, :credential}
  defp policy(provider) when provider in @live, do: :live
  defp policy(_), do: :static
end
