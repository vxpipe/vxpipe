defmodule Vxpipe.CallEngine.Speech.LanguageFeedTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Speech.LanguageFeed

  test "public metadata separates recognition and synthesis without an account lookup" do
    plug = fn conn ->
      assert {conn.host, conn.request_path} == {"api.deepgram.com", "/v1/models"}
      assert Plug.Conn.get_req_header(conn, "authorization") == []

      Req.Test.json(conn, %{
        stt: [%{canonical_name: "flux", languages: ["en", "es", "en"]}],
        tts: [%{canonical_name: "flux", languages: ["fr"]}]
      })
    end

    assert {:ok, %{"stt:flux" => ["en", "es"], "tts:flux" => ["fr"]}} =
             LanguageFeed.fetch("deepgram", :all, &no_credentials/1, plug: plug)
  end

  test "only the requested Soniox capability is fetched live and full refresh uses both endpoints" do
    owner = self()

    plug = fn conn ->
      assert conn.host == "api.eu.soniox.com"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer synthetic-key"]
      send(owner, {:requested, conn.request_path})
      id = if conn.request_path == "/v1/models", do: "stt-rt-v6", else: "tts-rt-v2"
      Req.Test.json(conn, %{models: [%{id: id, languages: [%{code: "en"}]}]})
    end

    credentials = fn "soniox" -> {:ok, %{"api_key" => "synthetic-key", "region" => "eu"}} end

    for {kind, paths, ids} <- [
          {:tts, ["/v1/tts-models"], ["tts-rt-v2"]},
          {:stt, ["/v1/models"], ["stt-rt-v6"]},
          {:all, ["/v1/models", "/v1/tts-models"], ["stt-rt-v6", "tts-rt-v2"]}
        ] do
      assert {:ok, catalog} = LanguageFeed.fetch("soniox", kind, credentials, plug: plug)
      assert catalog == Map.new(ids, &{&1, ["en"]})
      for path <- paths, do: assert_received({:requested, ^path})
      refute_received {:requested, _}
    end
  end

  test "authenticated metadata merges repeated model rows and rejects malformed codes" do
    plug = fn conn ->
      assert {conn.host, conn.request_path} == {"api.elevenlabs.io", "/v1/models"}
      assert Plug.Conn.get_req_header(conn, "xi-api-key") == ["synthetic-key"]

      Req.Test.json(conn, [
        %{model_id: "eleven_flash_v2_5", languages: [%{language_id: "fr"}]},
        %{model_id: "eleven_flash_v2_5", languages: [%{language_id: "en"}]}
      ])
    end

    credentials = fn "elevenlabs" -> {:ok, %{"api_key" => "synthetic-key"}} end

    assert {:ok, %{"eleven_flash_v2_5" => ["en", "fr"]}} =
             LanguageFeed.fetch("elevenlabs", :tts, credentials, plug: plug)

    bodies = [[%{"model_id" => "eleven_flash_v2_5", "languages" => [%{"language_id" => nil}]}]]
    assert {:error, :invalid_language_catalog} = LanguageFeed.normalize("elevenlabs", bodies)
  end

  test "a missing platform binding stops both a live miss and a full refresh" do
    missing = fn "elevenlabs" -> {:error, :provider_credential_not_found} end
    plug = fn _ -> flunk("unexpected request") end

    assert {:error, :provider_credential_not_found} =
             LanguageFeed.fetch("elevenlabs", :sts, missing, plug: plug)

    assert {:error, :provider_credential_not_found} =
             LanguageFeed.fetch_pages("elevenlabs", missing)
  end

  test "uninstalled sources never request credentials or an HTTP page" do
    plug = fn _ -> flunk("unexpected request") end

    for {provider, kind} <- [
          {"unknown", :all},
          {"morse_code", :tts},
          {"soniox", :sts},
          {"deepgram", :llm}
        ] do
      assert {:error, :language_catalog_unavailable} =
               LanguageFeed.fetch(provider, kind, &no_credentials/1, plug: plug)
    end
  end

  defp no_credentials(_), do: flunk("unexpected credential lookup")
end
