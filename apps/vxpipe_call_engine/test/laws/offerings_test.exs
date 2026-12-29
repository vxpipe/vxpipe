defmodule Vxpipe.CallEngine.Speech.OfferingLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.{Models.Scribe, NativeBinding, Offerings, Recognition}

  @moduletag :laws

  # Tags stand for the exact public binaries after decoding, before credential lookup.
  laws "only a complete speech key selects an offering" do
    law(exact(), expects: Offerings.same_key?({:stt, :host, :id}, {:stt, :host, :id}))
    law(kind(), expects: not Offerings.same_key?({:stt, :host, :id}, {:tts, :host, :id}))
    law(host(), expects: not Offerings.same_key?({:stt, :host, :id}, {:stt, :other, :id}))
    law(model(), expects: not Offerings.same_key?({:stt, :host, :id}, {:stt, :host, :next}))
  end

  laws "a recognizer may narrow but never restore prohibited local VAD" do
    law(enabled(), expects: Recognition.permits_vad?(true, true))
    law(restricted(), expects: Recognition.permits_vad?(true, false))
    law(disabled(), expects: Recognition.permits_vad?(false, false))
    law(widened(), expects: not Recognition.permits_vad?(false, true))
  end

  # The private configuration tag includes the preparation reference.
  laws "only the resolved native session, descriptor and private attempt may start" do
    law(original(), expects: NativeBinding.bound?({:a, :d, :x}, {:a, :d, :x}))
    law(session(), expects: not NativeBinding.bound?({:a, :d, :x}, {:b, :d, :x}))
    law(descriptor(), expects: not NativeBinding.bound?({:a, :d, :x}, {:a, :e, :x}))
    law(attempt(), expects: not NativeBinding.bound?({:a, :d, :x}, {:a, :d, :y}))
  end

  laws "a key-only recognition host does not enable unauthenticated access" do
    law(regional(), expects: Recognition.valid_auth?(:regional))
    law(key_only(), expects: Recognition.valid_auth?(:api_key))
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
end
