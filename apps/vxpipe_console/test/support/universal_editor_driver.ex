defmodule Vxpipe.Console.Test.UniversalEditorDriver do
  @moduledoc "Drives real editor save/publish controls in isolated headless Chrome."

  def build_assets(directory) do
    fixture = Path.expand("../fixtures/universal_editor.tsx", __DIR__)
    assets = Path.expand("../../assets", __DIR__)

    script = """
    require('esbuild').buildSync({entryPoints:[process.argv[1]],bundle:true,alias:{react:require('path').dirname(require.resolve('react/package.json')),'react-dom':require('path').dirname(require.resolve('react-dom/package.json'))},format:'esm',jsx:'automatic',outdir:process.argv[2],entryNames:'editor',assetNames:'[name]-[hash]',publicPath:'/__editor',loader:{'.woff2':'file','.woff':'file','.wav':'file'}});
    """

    case System.cmd("node", ["-e", script, fixture, directory],
           cd: assets,
           stderr_to_stdout: true
         ) do
      {_output, 0} -> :ok
      {output, _status} -> raise "editor asset build failed: #{output}"
    end
  end

  @upgrades %{
    "gpt-live-1.1" => {"GPT-Live 1", "GPT-Live 1.1"},
    "gpt-live-1.2" => {"GPT-Live 1", "GPT-Live 1.2"},
    "gemini-4-live" => {"Gemini 3.8 Live", "Gemini 4 Live"},
    "gemini-live-1" => {"Gemini 3.8 Live", "Gemini Live 1"},
    "gemini-live-duplex-1" => {"Gemini 3.8 Live", "Gemini Live Duplex 1"}
  }

  def run(url, provider_label, model) do
    session = "universal-editor-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    command = &command(session, &1)

    try do
      command.(["--args", "--no-sandbox", "open", url])
      command.(["set", "viewport", "1360", "900"])
      command.(["find", "role", "tab", "click", "--name", "Models", "--exact"])
      command.(["wait", "--text", provider_label])

      if upgrade = Map.get(@upgrades, model), do: upgrade_speech(command, upgrade)

      if provider_label == "Fish Audio" do
        command.(["find", "role", "button", "click", "--name", "Voice:"])
        command.(["find", "role", "radio", "click", "--name", "Office voice"])
        command.(["find", "role", "button", "click", "--name", "Use voice", "--exact"])
        command.(["wait", "--text", "Office voice"])
      end

      if model in ["live-3", "gpt-6-luna"] do
        command.(["find", "text", "assistant", "click", "--exact"])
        command.(["find", "role", "tab", "click", "--name", "Models", "--exact"])
        change_llm(command, "Google AI Studio")
        if model == "live-3", do: command.(["wait", "--text", "Set for this agent"])
        change_llm(command, "OpenAI")
        if model == "live-3", do: command.(["wait", "--text", "Inherited from call settings"])
      end

      command.(["find", "role", "button", "click", "--name", "More actions", "--exact"])
      command.(["find", "role", "menuitem", "click", "--name", "Save as draft", "--exact"])
      command.(["wait", "--fn", "window.universalEditorSaved?.revision === 1"])

      command.([
        "wait",
        "--fn",
        "Array.from(document.querySelectorAll('button')).some(button => button.textContent.trim() === 'Publish' && !button.disabled && !button.closest('[aria-hidden=true]'))"
      ])

      command.(["find", "role", "button", "click", "--name", "Publish", "--exact"])
      command.(["wait", "--fn", "window.universalEditorSaved?.publishedRevision === 1"])
      saved = command.(["eval", "window.universalEditorSaved"])
      command.(["open", url <> "?id=" <> URI.encode_www_form(saved["flowId"])])
      command.(["wait", "--text", "Published"])

      command.(["find", "text", "assistant", "click", "--exact"])
      command.(["find", "role", "tab", "click", "--name", "Models", "--exact"])
      command.(["wait", "--text", provider_label])
      check_selection(command, model)
      desktop = Path.join(System.tmp_dir!(), session <> "-desktop.png")
      command.(["screenshot", desktop])
      command.(["set", "viewport", "390", "844"])
      command.(["reload"])
      command.(["wait", "--text", "Published"])

      command.(["find", "text", "assistant", "click", "--exact"])

      command.([
        "wait",
        "--fn",
        "document.querySelector('[role=dialog]')?.getBoundingClientRect().x === 0"
      ])

      command.(["find", "role", "tab", "click", "--name", "Models", "--exact"])
      command.(["wait", "--text", provider_label])
      check_selection(command, model)
      phone = Path.join(System.tmp_dir!(), session <> "-phone.png")
      command.(["screenshot", phone])
      Map.put(saved, "screenshots", %{"desktop" => desktop, "phone" => phone})
    rescue
      error ->
        path = Path.join(System.tmp_dir!(), session <> "-failure.png")
        command.(["screenshot", path])
        IO.puts("UNIVERSAL_EDITOR_ERRORS " <> inspect(command.(["errors"])))

        reraise RuntimeError,
                [message: Exception.message(error) <> "; screenshot: " <> path],
                __STACKTRACE__
    after
      command.(["close"])
    end
  end

  defp upgrade_speech(command, {current, target}) do
    selector = ~s|[aria-label="Speech-to-Speech (STS)"] [aria-label="Model"]|

    command.([
      "wait",
      "--fn",
      "document.querySelector(#{JSON.encode!(selector)})?.innerText.trim() === #{JSON.encode!(current)}"
    ])

    command.(["click", selector])
    command.(["find", "role", "option", "click", "--name", target, "--exact"])
    command.(["wait", "--fn", "!document.querySelector('[role=listbox]')"])

    command.([
      "wait",
      "--fn",
      "document.querySelector(#{JSON.encode!(selector)})?.innerText.trim() === #{JSON.encode!(target)}"
    ])
  end

  defp change_llm(command, provider) do
    selector = ~s|[aria-label="Language model"] [data-field-path]:first-child [role=combobox]|
    command.(["click", selector])

    command.(["find", "role", "option", "click", "--name", provider, "--exact"])
    command.(["wait", "--fn", "!document.querySelector('[role=listbox]')"])

    command.([
      "wait",
      "--fn",
      "document.querySelector(#{JSON.encode!(selector)})?.innerText.trim() === #{JSON.encode!(provider)}"
    ])
  end

  defp check_selection(command, model) when model in ["live-3", "realtime-1-mini"] do
    command.(["wait", "--text", "Office voice"])
    expected = if model == "live-3", do: 1, else: 0

    command.([
      "wait",
      "--fn",
      "document.querySelectorAll('[aria-label=\"Language model\"]').length === #{expected}"
    ])
  end

  defp check_selection(command, model) when is_map_key(@upgrades, model) do
    {_, target} = Map.fetch!(@upgrades, model)
    command.(["wait", "--text", target])
    command.(["wait", "--fn", ~s|!document.querySelector('[aria-label="Language model"]')|])
  end

  defp check_selection(_, _), do: :ok

  defp command(session, arguments) do
    browser = System.find_executable("agent-browser") || raise "agent-browser is required"
    setsid = System.find_executable("setsid") || raise "setsid is required"

    {output, status} =
      System.cmd(setsid, ["--wait", browser, "--session", session, "--json" | arguments],
        stderr_to_stdout: true,
        env: [{"AGENT_BROWSER_DEFAULT_TIMEOUT", "30000"}]
      )

    case {status, JSON.decode(output)} do
      {0, {:ok, %{"success" => true, "data" => data}}} -> Map.get(data, "result", data)
      _failed -> raise "editor Chrome #{hd(arguments)} failed: #{output}"
    end
  end
end
