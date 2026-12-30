defmodule Vxpipe.CallEngine.Speech.CutoffModelsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{CapabilityCatalog, CutoffModels}
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.Offerings
  alias Vxpipe.Providers.Registry

  test "every installed TTS and STS model has a timing profile or an explicit fallback" do
    actual =
      for {provider, kinds} <- Registry.catalog(),
          kind <- kinds,
          kind in [:tts, :sts],
          {:ok, adapter} <- [Registry.resolve_capability(provider, kind)],
          model <- adapter.models(),
          do: {provider, kind, model.id}

    expected =
      for {provider, kind, _, models} <- CutoffModels.profiles(),
          model <- models,
          do: {provider, kind, model}

    assert Enum.sort(actual) == Enum.sort(expected)
  end

  for {provider, :tts, basis, models} <- CutoffModels.profiles(), model <- models do
    @tag provider: provider, model: model, basis: basis
    test "#{provider} #{model} preserves its #{basis} synthesis cutoff profile", ctx do
      assert {:ok, offer} = Offerings.resolve(:tts, ctx.provider, ctx.model)
      assert offer.rules.timing == ctx.basis
      assert offer.protocol.speech_protocol().timing == ctx.basis
    end
  end

  for {provider, :sts, basis, models} <- CutoffModels.profiles(), model <- models do
    @tag provider: provider, model: model, basis: basis
    test "#{provider} #{model} binds its #{basis} interruption evidence to the session", ctx do
      input = %{provider: ctx.provider, model: ctx.model}
      assert {:ok, selection} = CapabilitySelection.new(input, :speech_to_speech, [])
      assert {:ok, session} = CapabilityCatalog.adapter(selection)
      assert {:ok, options} = CapabilityCatalog.speech_options(selection)
      assert {:ok, descriptor} = session.configure(options)
      assert %{output_timing: timing} = descriptor
      assert timing == ctx.basis
    end
  end

  test "cutoff cases have unique model selectors" do
    selections = Enum.map(CutoffModels.hosted(:tts) ++ CutoffModels.hosted(:sts), &elem(&1, 1))
    assert length(selections) == 19
    assert selections == Enum.uniq(selections)
  end
end
