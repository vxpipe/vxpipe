defmodule Vxpipe.CallEngine.Speech.OfferingLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.{
    LanguageFeed,
    Models.Scribe,
    NativeBinding,
    Offerings,
    Recognition
  }

  alias Vxpipe.CallEngine.Speech.LocalBinding
  alias Vxpipe.CallEngine.Speech.Recognition.TurnDetection
  alias Vxpipe.CallEngine.VoiceCatalog.Snapshot
  @moduletag :laws

  # Tags stand for the exact public binaries after decoding, before credential lookup.
  laws "only a complete speech key selects an offering" do
    law(exact(), expects: Offerings.same_key?({:stt, :host, :id}, {:stt, :host, :id}))
    law(kind(), expects: not Offerings.same_key?({:stt, :host, :id}, {:tts, :host, :id}))
    law(host(), expects: not Offerings.same_key?({:stt, :host, :id}, {:stt, :other, :id}))
    law(model(), expects: not Offerings.same_key?({:stt, :host, :id}, {:stt, :host, :next}))
  end

  # A snapshot key is shared by the provider's eligible public models.
  laws "only a single source can populate a shared voice snapshot" do
    law(one_voice_source(), expects: Snapshot.shareable?(true, true, false))
    law(combined_catalog(), expects: Snapshot.shareable?(true, false, true))
    law(uncatalogued_sibling(), expects: not Snapshot.shareable?(true, false, false))
    law(mixed_voice_sources(), expects: not Snapshot.shareable?(false, false, true))
  end

  # Installation refers to the requested speech capability, not just its manifest.
  laws "a language feed cannot lend its credential scope to an unavailable capability" do
    law(public_feed(), expects: LanguageFeed.access(:public, true) == :public)
    law(scoped_feed(), expects: LanguageFeed.access(:platform, true) == :platform)
    law(no_public_feed(), expects: LanguageFeed.access(:public, false) == :unavailable)
    law(no_scoped_feed(), expects: LanguageFeed.access(:platform, false) == :unavailable)
    law(unknown_feed(), expects: LanguageFeed.access(:other, true) == :unavailable)
  end

  # Admission verifies the protocol, pinned implementation and exact offering key.
  laws "only a verified local transport is exempt from credential lookup" do
    law(valid_local(), expects: LocalBinding.credential_free?(:local, true))
    law(invalid_local(), expects: not LocalBinding.credential_free?(:local, false))
    law(valid_remote(), expects: not LocalBinding.credential_free?(:websocket, true))
    law(unknown_transport(), expects: not LocalBinding.credential_free?(nil, true))
  end

  # Tags stand for the full local provider, ID, model module and variant.
  laws "a local declaration serves only its own key without a credential" do
    law(local(), expects: LocalBinding.permits?(:local, :local, nil))
    law(hosted(), expects: not LocalBinding.permits?(:local, :hosted, nil))
    law(named(), expects: not LocalBinding.permits?(:local, :local, :saved))
  end

  laws "a second local host can reuse a model but cannot borrow another binding" do
    law(guest_binding(),
      expects:
        LocalBinding.permits?(
          {:guest, :tones, :morse_sts, :local},
          {:guest, :tones, :morse_sts, :local},
          nil
        )
    )

    law(wrong_local_owner(),
      expects:
        not LocalBinding.permits?(
          {:guest, :tones, :morse_sts, :local},
          {:direct, :tones, :morse_sts, :local},
          nil
        )
    )

    law(wrong_local_variant(),
      expects:
        not LocalBinding.permits?(
          {:guest, :tones, :morse_sts, :local},
          {:guest, :tones, :morse_sts, :duplex},
          nil
        )
    )

    law(named_local_selection(),
      expects:
        not LocalBinding.permits?(
          {:guest, :tones, :morse_sts, :local},
          {:guest, :tones, :morse_sts, :local},
          :named
        )
    )
  end

  laws "a recognizer may narrow but never restore prohibited local VAD" do
    law(enabled(), expects: Recognition.permits_vad?(true, true))
    law(restricted(), expects: Recognition.permits_vad?(true, false))
    law(disabled(), expects: Recognition.permits_vad?(false, false))
    law(widened(), expects: not Recognition.permits_vad?(false, true))
    law(malformed(), expects: not Recognition.permits_vad?(true, :invalid))
  end

  # The private configuration tag includes the preparation reference.
  laws "only the resolved native session, descriptor and private attempt may start" do
    law(original(), expects: NativeBinding.bound?({:a, :d, :x}, {:a, :d, :x}))
    law(session(), expects: not NativeBinding.bound?({:a, :d, :x}, {:b, :d, :x}))
    law(descriptor(), expects: not NativeBinding.bound?({:a, :d, :x}, {:a, :e, :x}))
    law(attempt(), expects: not NativeBinding.bound?({:a, :d, :x}, {:a, :d, :y}))
  end

  laws "hosted recognition requires an explicit authentication policy" do
    law(regional(), expects: Recognition.valid_auth?(:regional))
    law(key_only(), expects: Recognition.valid_auth?(:api_key))
    law(tenant_origin(), expects: Recognition.valid_auth?(:origin))
    law(anonymous(), expects: not Recognition.valid_auth?(:anonymous))
  end

  laws "a variant may narrow the number of ordered hints" do
    law(auto(), expects: Recognition.allowed_hints?(0, 0))
    law(unsupported(), expects: not Recognition.allowed_hints?(1, 0))
    law(six(), expects: Recognition.allowed_hints?(6, 6))
    law(seven(), expects: not Recognition.allowed_hints?(7, 6))
    law(unbounded(), expects: not Recognition.allowed_hints?(:all, 6))
  end

  laws "Scribe accepts secondary languages only with a primary" do
    law(automatic(), expects: Scribe.valid_group?(false, false))
    law(primary(), expects: Scribe.valid_group?(true, false))
    law(ordered(), expects: Scribe.valid_group?(true, true))
    law(secondary_only(), expects: not Scribe.valid_group?(false, true))
  end

  # Tags stand for the distinct trusted input modules, independent of optional commands.
  laws "a protocol requires the same recognition settings as its model" do
    law(hints(), expects: Recognition.same_input?(:hints, :hints))
    law(primary_shape(), expects: Recognition.same_input?(:primary, :primary))
    law(wrong_list(), expects: not Recognition.same_input?(:primary, :hints))
    law(wrong_code(), expects: not Recognition.same_input?(:hints, :primary))
  end

  laws "a recognition protocol must identify an available usage source" do
    law(measured(), expects: Recognition.valid_provenance?(:locally_measured))
    law(reported(), expects: Recognition.valid_provenance?(:provider_reported))
    law(guessed(), expects: not Recognition.valid_provenance?(:estimated))
  end

  laws "the protocol wait stays within the conversational session budget" do
    law(delayed(), expects: Recognition.valid_wait?(4000))
    law(maximum(), expects: Recognition.valid_wait?(10000))
    law(expired(), expects: not Recognition.valid_wait?(0))
    law(excessive(), expects: not Recognition.valid_wait?(10001))
  end

  laws "manual endpoint control needs a protocol with a real turn command" do
    law(provider_mode(), expects: TurnDetection.mode(false) == :automatic)
    law(local_mode(), expects: TurnDetection.mode(true) == :manual)
    law(manual_control(), expects: TurnDetection.allowed_mode?(:manual, true))
    law(unsupported_mode(), expects: not TurnDetection.allowed_mode?(:manual, false))
    law(automatic_control(), expects: TurnDetection.allowed_mode?(:automatic, false))
  end
end
