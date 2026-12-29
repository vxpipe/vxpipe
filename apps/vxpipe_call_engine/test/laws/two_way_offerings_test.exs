defmodule Vxpipe.CallEngine.Speech.TwoWayOfferingLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.{Descriptor, NativeBinding, TwoWay}
  @moduletag :laws

  laws "only a conversational descriptor can supply the two-way usage identity" do
    law(conversation(), expects: TwoWay.descriptor_kind?(:sts))
    law(synthesis_descriptor(), expects: not TwoWay.descriptor_kind?(:tts))
    law(recognition_descriptor(), expects: not TwoWay.descriptor_kind?(:stt))
  end

  # The session supplies the timing evidence used for interruption. Usage labels are independent.
  laws "only two-way sessions declare how to cut interrupted output" do
    law(optional_words(), expects: Descriptor.valid_output_timing?(:sts, :optional_word))
    law(continuous(), expects: Descriptor.valid_output_timing?(:sts, :local_burst))
    law(no_default(), expects: not Descriptor.valid_output_timing?(:sts, nil))
    law(no_host_dispatch(), expects: not Descriptor.valid_output_timing?(:sts, :google))
    law(no_foreign_timing(), expects: not Descriptor.valid_output_timing?(:stt, :fragment))
    law(separate_synthesis(), expects: not Descriptor.valid_output_timing?(:tts, :receipt))
    law(no_two_way(), expects: Descriptor.valid_output_timing?(:stt, nil))
  end

  # A non-native registry entry can omit the session field.
  laws "a two-way session requires its own native offering" do
    law(selected(),
      expects:
        TwoWay.session_for?(
          %{__struct__: Vxpipe.CallEngine.Speech.Offering, capability: :sts, session: :live},
          :live
        )
    )

    law(sibling(),
      expects:
        not TwoWay.session_for?(
          %{__struct__: Vxpipe.CallEngine.Speech.Offering, capability: :sts, session: :live},
          :duplex
        )
    )

    law(other_capability(),
      expects:
        not TwoWay.session_for?(
          %{__struct__: Vxpipe.CallEngine.Speech.Offering, capability: :tts, session: :live},
          :live
        )
    )

    law(stream(), expects: not TwoWay.session_for?(%{capability: :stt}, :live))
  end

  # Runtime cases also supply numerically equal, non-integer versions.
  laws "native credential metadata must retain its version and scope" do
    law(original(),
      expects:
        NativeBinding.bound?(%{"version" => 1, "scope" => "tenant"}, %{
          "version" => 1,
          "scope" => "tenant"
        })
    )

    law(replaced(), expects: not NativeBinding.bound?(%{"version" => 1}, %{"version" => 2}))
    law(string(), expects: not NativeBinding.bound?(%{"version" => 1}, %{"version" => "1"}))

    law(scope(),
      expects: not NativeBinding.bound?(%{"scope" => "platform"}, %{"scope" => "tenant"})
    )
  end

  # Production plans bind no test wire. An explicit fixture binds the module and options together.
  laws "session transport must equal the prepared transport" do
    law(unmodified(), expects: NativeBinding.bound?(%{}, %{}))
    law(injected(), expects: not NativeBinding.bound?(%{}, %{wire_module: :wire}))
    law(missing(), expects: not NativeBinding.bound?(%{wire_module: :wire}, %{}))

    law(changed(),
      expects: not NativeBinding.bound?(%{wire_options: :one}, %{wire_options: :two})
    )
  end

  laws "only activated conversational settings can reach session startup" do
    law(early(), expects: not NativeBinding.startable?(:sts, :pending))
    law(complete(), expects: NativeBinding.startable?(:sts, :ready))
    law(unknown(), expects: not NativeBinding.startable?(:sts, :other))
    law(recognition(), expects: NativeBinding.startable?(:stt, :ready))
    law(synthesis(), expects: NativeBinding.startable?(:tts, :ready))
  end

  # Inputs are trusted declaration tags. Runtime tests cover the corresponding commands and events.
  laws "a continuous duplex stream cannot release on a turn boundary" do
    law(turns(), expects: TwoWay.output?(:turns, :generation_boundary, :room, :stop))
    law(duplex(), expects: TwoWay.output?(:continuous, :transcript_end, :provider, :mute))
    law(crossed(), expects: not TwoWay.output?(:continuous, :generation_boundary, :room, :stop))
    law(turn_hold(), expects: not TwoWay.output?(:turns, :generation_boundary, :room, :mute))

    law(duplex_hold(),
      expects: not TwoWay.output?(:continuous, :transcript_end, :provider, :stop)
    )
  end

  laws "protocol selection cannot swap a model's shape, timing or reasoning source" do
    law(equal_media(), expects: TwoWay.same_mode?({16_000, 24_000}, {16_000, 24_000}))
    law(reversed_media(), expects: not TwoWay.same_mode?({16_000, 24_000}, {24_000, 16_000}))
    law(same(), expects: TwoWay.same_mode?({:turns, :word, :native}, {:turns, :word, :native}))

    law(shape(),
      expects: not TwoWay.same_mode?({:turns, :word, :native}, {:continuous, :word, :native})
    )

    law(timing(),
      expects: not TwoWay.same_mode?({:turns, :word, :native}, {:turns, :burst, :native})
    )

    law(backend(),
      expects: not TwoWay.same_mode?({:turns, :word, :native}, {:turns, :word, :agent})
    )
  end
end
