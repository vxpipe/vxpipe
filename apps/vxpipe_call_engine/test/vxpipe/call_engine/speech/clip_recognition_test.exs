defmodule Vxpipe.CallEngine.Speech.ClipRecognitionTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.ClipTestProvider
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{ClipRecognition, Offering, Offerings, STTOffering}
  alias Vxpipe.Providers.MorseCode.STTSession

  test "Voxtral opts into paced agent audio only, leaving the Morse contract unchanged" do
    id = "voxtral-mini-transcribe-realtime-3-0"
    assert {:ok, offer} = Offerings.resolve(:stt, "mistral", id)
    assert ClipRecognition.eligible?(offer, offer.session)
    assert ClipRecognition.streaming?(offer)
    refute offer.protocol.speech_protocol()[:buffered_input?]
    assert {:ok, local} = Offerings.resolve(:stt, "morse_code", "morse")
    refute ClipRecognition.streaming?(local)
    refute ClipRecognition.streaming?(%{offer | id: "another"})

    assert {:ok, selection} =
             CapabilitySelection.new(%{provider: "mistral", model: id}, :speech_to_text, [
               "selection"
             ])

    assert {:ok, %{format: %{sample_rate: 16_000}}} = ClipRecognition.describe(selection)
    assert {:error, _} = ClipRecognition.describe(%{selection | vad: true})
  end

  test "an effective offering needs both finite termination and approval for buffered PCM" do
    assert {:ok, %Offering{} = local} = Offerings.resolve(:stt, "morse_code", "morse")

    assert {:ok, adapter, %STTOffering{} = flux, []} =
             Offerings.recognizer("deepgram", "flux-general-en", [])

    assert {:ok, %Offering{} = hosted} = Offerings.resolve(:stt, "soniox", "stt-rt-v6")
    assert :force_end_turn in flux.controls
    assert :finite_input in hosted.rules.controls
    refute ClipRecognition.eligible?(flux, adapter)
    refute ClipRecognition.eligible?(hosted, hosted.session)

    refute ClipRecognition.eligible?(
             ClipTestProvider.offer(),
             Vxpipe.CallEngine.SpeechSessionProbe
           )

    refute ClipRecognition.eligible?(local, ClipTestProvider)
    assert ClipRecognition.eligible?(local, local.session)

    refute ClipRecognition.eligible?(
             %{local | rules: %{local.rules | controls: []}},
             local.session
           )

    assert ClipRecognition.eligible?(ClipTestProvider.offer(), ClipTestProvider)
  end

  test "an ineligible variant cannot borrow the adapter's clip support" do
    assert {:ok, offers} = ClipTestProvider.offerings()

    for id <- ["encoded", "conversational", "unbuffered"] do
      assert {:ok, variant} = Offerings.fetch(offers, :stt, "fixture", id)
      refute ClipRecognition.eligible?(variant, ClipTestProvider)
    end
  end

  test "a matching finite PCM descriptor above the clip sample rate is rejected" do
    options = [encoding: :linear16, sample_rate: 96_000]
    assert {:ok, descriptor} = ClipTestProvider.configure(options)
    assert descriptor.format.sample_rate == 96_000

    assert {:error, :unsupported_clip_recognition} =
             ClipRecognition.configure(
               ClipTestProvider.offer(),
               {ClipTestProvider, options},
               [],
               descriptor.format
             )
  end

  test "a finite descriptor cannot silently substitute another model at the same rate" do
    assert {:ok, offers} = ClipTestProvider.offerings()
    assert {:ok, variant} = Offerings.fetch(offers, :stt, "fixture", "mismatched")
    options = [model: variant.id, encoding: :linear16, sample_rate: 16_000]
    assert ClipRecognition.eligible?(variant, ClipTestProvider)
    assert {:ok, descriptor} = ClipTestProvider.configure(options)
    assert descriptor.finite_input?
    assert descriptor.usage_identity.model != variant.id

    assert {:error, :unsupported_clip_recognition} =
             ClipRecognition.configure(
               variant,
               {ClipTestProvider, options},
               [],
               descriptor.format
             )
  end

  test "undeclared recognizers cannot ask a supplied protocol about buffered input" do
    refute ClipRecognition.eligible?(
             %{ClipTestProvider.offer() | protocol: nil},
             ClipTestProvider
           )

    refute ClipRecognition.eligible?(%{ClipTestProvider.offer() | provider: 5}, ClipTestProvider)
    refute ClipRecognition.eligible?(nil, ClipTestProvider)
  end

  test "the selected language and rate apply to the actual adapter, without caller VAD" do
    {:ok, selection} =
      CapabilitySelection.new(
        %{provider: "morse_code", model: "morse", options: %{sample_rate: 16_000}},
        :speech_to_text,
        ["selection"]
      )

    {:ok, offer} = Offerings.resolve(:stt, "morse_code", "morse")
    {:ok, options} = Offering.selection_options(offer, selection)
    {:ok, descriptor} = STTSession.configure(options)
    format = descriptor.format
    assert {:ok, binding} = ClipRecognition.bind(selection, {STTSession, options}, [], format)
    assert binding.descriptor == descriptor

    assert {:error, _} =
             ClipRecognition.bind(selection, {STTSession, options}, [unexpected: true], format)

    assert {:error, _} =
             ClipRecognition.bind(
               %{selection | credential_name: "other"},
               {STTSession, options},
               [],
               format
             )

    assert {:error, _} =
             ClipRecognition.bind(
               selection,
               {STTSession, Keyword.put(options, :unit_duration_ms, 40)},
               [],
               format
             )

    assert {:error, _} =
             ClipRecognition.bind(
               selection,
               {STTSession, [{:sample_rate, 48_000} | options]},
               [],
               format
             )

    refute inspect(binding) =~ "sample_rate"

    assert {:error, _} =
             ClipRecognition.bind(%{selection | vad: true}, {STTSession, options}, [], format)

    assert {:error, _} =
             ClipRecognition.bind(
               %{selection | languages: ["en"]},
               {STTSession, options},
               [],
               format
             )

    assert {:error, _} =
             ClipRecognition.bind(selection, {STTSession, [sample_rate: 24_000]}, [], format)

    assert {:error, _} = ClipRecognition.bind(selection, {ClipTestProvider, options}, [], format)

    for invalid <- [
          %{format | sample_rate: 24_000},
          %{format | channels: 2},
          %{format | signed?: false},
          %{format | byte_order: :big},
          %{format | encoding: :opus}
        ] do
      assert {:error, _} = ClipRecognition.bind(selection, {STTSession, options}, [], invalid)
    end
  end

  test "a stream profile opts in explicitly and the configured descriptor must agree" do
    offer = ClipTestProvider.offer()
    options = [encoding: :linear16, sample_rate: 16_000, language_hints: ["en"]]
    assert {:ok, descriptor} = ClipTestProvider.configure(options)
    assert descriptor.finite_input?
    assert {:ok, no_finish} = STTOffering.configure(%{offer | controls: []}, options)
    refute no_finish.finite_input?

    assert {:error, _} =
             ClipRecognition.configure(
               %{offer | id: "other"},
               {ClipTestProvider, options},
               [],
               descriptor.format
             )

    assert {:error, _} =
             ClipRecognition.configure(offer, {ClipTestProvider, options}, [], %{
               descriptor.format
               | sample_rate: 48_000
             })

    assert {:ok, _} =
             ClipRecognition.configure(offer, {ClipTestProvider, options}, [], descriptor.format)

    assert {:error, _} =
             ClipRecognition.configure(
               offer,
               {ClipTestProvider, Keyword.put(options, :language_hints, ["es"])},
               [],
               descriptor.format
             )

    assert {:error, _} = ClipRecognition.configure(offer, {STTSession, []}, [], descriptor.format)

    assert {:error, _} =
             ClipRecognition.configure(
               offer,
               {Vxpipe.CallEngine.SpeechSessionProbe, []},
               [],
               descriptor.format
             )
  end
end
