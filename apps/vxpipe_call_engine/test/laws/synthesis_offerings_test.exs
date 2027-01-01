defmodule Vxpipe.CallEngine.Speech.SynthesisOfferingLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.{ContextTTSProvider, NativeBinding, Synthesis}

  alias Vxpipe.Providers.Cartesia.TTS, as: SonicProtocol

  alias Vxpipe.CallEngine.Speech.PersistentTTSProvider

  @moduletag :laws

  # Local synthesis emits untimed PCM and cancels in the encoder.
  laws "only initialized untimed encoding can use local synthesis" do
    law(local(),
      expects: Synthesis.local_stream?(:encoded, :untimed_control, :cancel, :initialized)
    )

    law(no_socket(),
      expects: not Synthesis.local_stream?(:encoded, :untimed_socket, :cancel, :initialized)
    )

    law(no_encoder_drain(),
      expects: not Synthesis.local_stream?(:encoded, :untimed_control, :drain, :initialized)
    )

    law(no_provider(),
      expects:
        not Synthesis.local_stream?(:encoded, :untimed_control, :cancel, :provider_acknowledged)
    )
  end

  # Whether the catalog declares a finite list and whether its model enforces it.
  laws "a fixed synthesis picker is backed by an enforced, nonempty voice list" do
    law(fixed(), expects: Synthesis.finite_voices?(true, true))
    law(unrestricted(), expects: not Synthesis.finite_voices?(false, true))
    law(empty(), expects: not Synthesis.finite_voices?(true, false))
  end

  # Input describes the terminal, timing evidence and interruption command on a persistent wire.
  laws "an estimated word stream drains through done without inventing receipts" do
    law(done(),
      expects: PersistentTTSProvider.stream?(:done, :estimated_word, :drain, :initialized)
    )

    law(no_estimate_as_fact(),
      expects: not PersistentTTSProvider.stream?(:done, :word, :drain, :initialized)
    )

    law(no_done_receipt(),
      expects: not PersistentTTSProvider.stream?(:done, :receipt, :drain, :initialized)
    )

    law(no_cancel(),
      expects: not PersistentTTSProvider.stream?(:done, :estimated_word, :cancel, :initialized)
    )

    law(no_ack(),
      expects:
        not PersistentTTSProvider.stream?(:done, :estimated_word, :drain, :provider_acknowledged)
    )
  end

  # Only an acknowledged, interruptible stream can provide the caller-heard receipt.
  laws "a receipt requires speech completion or the matching interrupt" do
    law(interrupt(),
      expects:
        PersistentTTSProvider.stream?(
          :speech_completed,
          :receipt,
          :interrupt,
          :provider_acknowledged
        )
    )

    law(no_estimate(),
      expects:
        not PersistentTTSProvider.stream?(
          :speech_completed,
          :estimated_word,
          :interrupt,
          :provider_acknowledged
        )
    )

    law(no_early_ready(),
      expects:
        not PersistentTTSProvider.stream?(:speech_completed, :receipt, :interrupt, :initialized)
    )

    law(no_drain(),
      expects:
        not PersistentTTSProvider.stream?(
          :speech_completed,
          :receipt,
          :drain,
          :provider_acknowledged
        )
    )
  end

  # Wire settings are trusted declaration tags. Public language values never select the tag.
  laws "Sonic language encoding must be known even when no language is sent" do
    law(base(), expects: SonicProtocol.valid_encoding?(:language))
    law(regional(), expects: SonicProtocol.valid_encoding?(:locale))
    law(no_default(), expects: not SonicProtocol.valid_encoding?(nil))
    law(no_other(), expects: not SonicProtocol.valid_encoding?(:other))
  end

  # The host, descriptor, private configuration and transport are selected before allocation.
  # Atoms stand in for opaque runtime identities. Integration tests exercise actual handoffs.
  laws "a prepared synthesis request is bound to the selected transport" do
    law(same(), expects: NativeBinding.bound?({:a, :d, :x, :driver}, {:a, :d, :x, :driver}))
    law(swapped(), expects: not NativeBinding.bound?({:a, :d, :x, :driver}, {:a, :d, :x, :other}))
    law(missing(), expects: not NativeBinding.bound?({:a, :d, :x, :driver}, {:a, :d, :x, nil}))
  end

  # The connection stores the emitted model name and rate before the socket
  # starts. Atoms represent the opaque wire names carried by the Begin frame.
  laws "a synthesis acknowledgement matches the emitted name and sample rate" do
    law(translated_name(), expects: NativeBinding.bound?({:wire, 16_000}, {:wire, 16_000}))
    law(public_name(), expects: not NativeBinding.bound?({:wire, 16_000}, {:public, 16_000}))
    law(other_rate(), expects: not NativeBinding.bound?({:wire, 24_000}, {:wire, 16_000}))
  end

  # The host can indicate language inference only if its model supports it.
  laws "a fallback to input text needs permission and no explicit choices" do
    law(text_fallback(), expects: Synthesis.input_text_fallback?(true, false))
    law(undeclared_fallback(), expects: not Synthesis.input_text_fallback?(false, false))
    law(explicit_choices(), expects: not Synthesis.input_text_fallback?(true, true))
  end

  # A model may name supported text languages without a socket language field.
  laws "a transport cannot silently omit a mandatory language" do
    law(selected(), expects: Synthesis.language_source?(:parameter, true, true))
    law(by_voice(), expects: Synthesis.language_source?(:voice, false, true))
    law(no_voice_language(), expects: not Synthesis.language_source?(:voice, true, true))
    law(in_text(), expects: Synthesis.language_source?(:input_text, false, true))
    law(missing_input(), expects: not Synthesis.language_source?(:input_text, true, true))
    law(unlisted(), expects: Synthesis.language_source?(:none, false, false))
    law(crossed(), expects: not Synthesis.language_source?(:none, false, true))
    law(absent(), expects: not Synthesis.language_source?(:none, true, false))
  end

  # The resolver computes membership after intersecting provider and model languages.
  laws "a required wire language cannot be omitted or escape the allowed set" do
    law(automatic(), expects: Synthesis.language?(false, nil, false))
    law(accepted(), expects: Synthesis.language?(true, :allowed, true))
    law(required_language(), expects: not Synthesis.language?(true, nil, false))
    law(malformed(), expects: not Synthesis.language?(true, nil, true))
    law(unsupported(), expects: not Synthesis.language?(false, :unknown, false))
  end

  # Inputs represent validated names. The driver owns the catalog and syntax check.
  laws "a named voice requirement cannot be removed by a model exception" do
    law(validated(), expects: Synthesis.voice_policy?(false, false))
    law(allow_list(), expects: Synthesis.voice_policy?(false, true))
    law(named(), expects: Synthesis.voice_policy?(true, true))
    law(widened(), expects: not Synthesis.voice_policy?(true, false))
  end

  # The worker must emit the timing evidence promised by the offering.
  laws "a request can promise only its own validated timing profile" do
    law(control(), expects: Synthesis.request_timing?(:untimed_control, :untimed_control))

    law(distinct_control(),
      expects: not Synthesis.request_timing?(:untimed_control, :untimed_socket)
    )

    law(estimate(), expects: Synthesis.request_timing?(:estimated_word, :estimated_word))
    law(not_a_word(), expects: not Synthesis.request_timing?(:estimated_word, :word))
    law(not_an_estimate(), expects: not Synthesis.request_timing?(:word, :estimated_word))
    law(word(), expects: Synthesis.request_timing?(:word, :word))
    law(untimed(), expects: Synthesis.request_timing?(:untimed_socket, :untimed_socket))
    law(invented_words(), expects: not Synthesis.request_timing?(:word, :untimed_socket))
    law(lost_words(), expects: not Synthesis.request_timing?(:untimed_socket, :word))
    law(unsupported_basis(), expects: not Synthesis.request_timing?(:receipt, :receipt))
  end

  # Socket compatibility and codec-specific timing are checked at the binding boundary.
  # Socket tags stand for modules. The real adapter checks the selected callbacks.
  laws "a context session uses its declaration unless the wire is explicitly set" do
    law(declared_socket(),
      expects: ContextTTSProvider.socket({:context, :declared}, :error) == :declared
    )

    law(injected_socket(),
      expects: ContextTTSProvider.socket({:context, :declared}, {:ok, :other}) == :other
    )

    law(nil_socket(),
      expects: ContextTTSProvider.socket({:context, :declared}, {:ok, nil}) == nil
    )

    law(wrong_socket(), expects: ContextTTSProvider.socket({:request, :declared}, :error) == nil)
  end

  laws "a context uses its own terminal and never promises playback receipts" do
    law(closed_context(),
      expects: ContextTTSProvider.stream?(:context_end, :character, :drain_context)
    )

    law(untimed_drain(),
      expects: ContextTTSProvider.stream?(:context_end, :untimed_socket, :drain_context)
    )

    law(no_reconnect(),
      expects: not ContextTTSProvider.stream?(:context_end, :untimed_socket, :replace_socket)
    )

    law(character(), expects: ContextTTSProvider.stream?(:context_end, :character, :cancel))
    law(word_stream(), expects: ContextTTSProvider.stream?(:context_end, :word, :cancel))
    law(no_receipt(), expects: not ContextTTSProvider.stream?(:context_end, :receipt, :cancel))
    law(no_request(), expects: not ContextTTSProvider.stream?(:response_end, :word, :cancel))
    law(no_ignore(), expects: not ContextTTSProvider.stream?(:context_end, :word, :ignore))
  end

  # A request task completes on response end and can be cancelled by its owner.
  # The event-stream decoder supplies audio only.
  laws "an untimed audio request never promises flush, receipts or uninterrupted output" do
    law(request(), expects: Synthesis.request?(:response_end, :untimed_socket, :cancel))
    law(receipts(), expects: not Synthesis.request?(:response_end, :receipt, :cancel))
    law(flush(), expects: not Synthesis.request?(:flush, :untimed_socket, :cancel))
    law(interruption(), expects: not Synthesis.request?(:response_end, :untimed_socket, :ignore))
  end
end
