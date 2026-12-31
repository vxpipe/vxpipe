defmodule Vxpipe.CallEngine.Speech.TwoWayOfferingLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.PlanStartup.AgentTranscription
  alias Vxpipe.CallEngine.Speech.{Descriptor, NativeBinding, TwoWay}
  @moduletag :laws

  # Room format and clip descriptor validation have already required mono signed PCM.
  laws "post-playback recognition needs matching rates and cannot verify a fixed opening" do
    law(matching(), expects: AgentTranscription.compatible?(:generated, 16_000, 16_000))
    law(fixed(), expects: not AgentTranscription.compatible?(:fixed, 16_000, 16_000))
    law(mismatch(), expects: not AgentTranscription.compatible?(:generated, 16_000, 48_000))
  end

  laws "only a conversational descriptor can supply the two-way usage identity" do
    law(conversation(), expects: TwoWay.descriptor_kind?(:sts))
    law(synthesis_descriptor(), expects: not TwoWay.descriptor_kind?(:tts))
    law(recognition_descriptor(), expects: not TwoWay.descriptor_kind?(:stt))
  end

  laws "local turn signals use their own input events and no response start" do
    law(signal_turns(), expects: TwoWay.Local.mode?(:turns, :untimed_control, :absent))
    law(signal_hosted(), expects: not TwoWay.Local.mode?(:turns, :optional_word, :absent))
    law(signal_crossed(), expects: not TwoWay.Local.mode?(:continuous, :untimed_control, :absent))

    law(signal_unexpected_start(),
      expects: not TwoWay.Local.mode?(:turns, :untimed_control, :required)
    )
  end

  laws "only continuous local words use the duplex signal mode" do
    law(signal_duplex(), expects: TwoWay.Local.mode?(:continuous, :local_word, :required))
    law(signal_missing(), expects: not TwoWay.Local.mode?(:continuous, :local_word, :absent))
    law(signal_mixed(), expects: not TwoWay.Local.mode?(:turns, :local_word, :required))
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
  laws "closing input on cutover requires a stopped session" do
    law(stops(), expects: Descriptor.valid_input_cutover?(:close, :stop))
    law(optional(), expects: Descriptor.valid_input_cutover?(nil, :mute))
    law(muted(), expects: not Descriptor.valid_input_cutover?(:close, :mute))
    law(unknown_cutover(), expects: not Descriptor.valid_input_cutover?(:reuse, :stop))
  end

  laws "continuous streams require provider interruptions and mute on hold" do
    law(realtime(), expects: TwoWay.output?(:turns, :transcript_end, :room, :stop))

    law(realtime_provider(),
      expects: not TwoWay.output?(:turns, :transcript_end, :provider, :stop)
    )

    law(turns(), expects: TwoWay.output?(:turns, :generation_boundary, :room, :stop))
    law(duplex(), expects: TwoWay.output?(:continuous, :transcript_end, :provider, :mute))

    law(reply_stream(),
      expects: TwoWay.output?(:continuous, :generation_boundary, :provider, :mute)
    )

    law(reply_stop(),
      expects: not TwoWay.output?(:continuous, :generation_boundary, :provider, :stop)
    )

    law(crossed(), expects: not TwoWay.output?(:continuous, :generation_boundary, :room, :stop))
    law(turn_hold(), expects: not TwoWay.output?(:turns, :generation_boundary, :room, :mute))

    law(duplex_hold(),
      expects: not TwoWay.output?(:continuous, :transcript_end, :provider, :stop)
    )
  end

  # Both installed profiles and runtime descriptors check this same settlement rule.
  laws "transcript-end settlement cannot wait for an absent native output" do
    law(both_streams(), expects: Descriptor.valid_transcripts?(true, true, :transcript_end))
    law(output_only(), expects: Descriptor.valid_transcripts?(false, true, :transcript_end))
    law(input_only(), expects: not Descriptor.valid_transcripts?(true, false, :transcript_end))
    law(audio_only(), expects: not Descriptor.valid_transcripts?(false, false, :transcript_end))

    law(finite_generation(),
      expects: Descriptor.valid_transcripts?(false, false, :generation_boundary)
    )

    law(unknown_stream(),
      expects: not Descriptor.valid_transcripts?(nil, true, :generation_boundary)
    )
  end

  laws "only agent-authored replies require a separate LLM" do
    law(agent(), expects: TwoWay.reply_by?(:agent, :agent))
    law(native(), expects: TwoWay.reply_by?(:native, :provider))
    law(delegated(), expects: TwoWay.reply_by?(:delegated, :provider))
    law(agent_as_native(), expects: not TwoWay.reply_by?(:agent, :provider))
    law(extra_agent(), expects: not TwoWay.reply_by?(:native, :agent))
    law(extra_delegate(), expects: not TwoWay.reply_by?(:delegated, :agent))
    law(unrecognized(), expects: not TwoWay.reply_by?(:other, :provider))
    law(reply_started(), expects: TwoWay.valid_response_mode?(:agent, :required))
    law(missing_start(), expects: not TwoWay.valid_response_mode?(:agent, :optional))
    law(provider_option(), expects: TwoWay.valid_response_mode?(:native, :optional))
    law(delegated_option(), expects: TwoWay.valid_response_mode?(:delegated, :optional))
  end

  laws "protocol selection cannot swap shape, timing, reasoning or settlement" do
    law(settlement(),
      expects:
        not TwoWay.same_mode?(
          {:turns, :optional_word, :native, :generation_boundary},
          {:turns, :optional_word, :native, :transcript_end}
        )
    )

    law(equal_media(), expects: TwoWay.same_mode?({16_000, 24_000}, {16_000, 24_000}))
    law(reversed_media(), expects: not TwoWay.same_mode?({16_000, 24_000}, {24_000, 16_000}))

    law(same(),
      expects:
        TwoWay.same_mode?(
          {:turns, :word, :native, :generation_boundary},
          {:turns, :word, :native, :generation_boundary}
        )
    )

    law(shape(),
      expects:
        not TwoWay.same_mode?(
          {:turns, :word, :native, :generation_boundary},
          {:continuous, :word, :native, :generation_boundary}
        )
    )

    law(timing(),
      expects:
        not TwoWay.same_mode?(
          {:turns, :word, :native, :generation_boundary},
          {:turns, :burst, :native, :generation_boundary}
        )
    )

    law(backend(),
      expects:
        not TwoWay.same_mode?(
          {:turns, :word, :native, :generation_boundary},
          {:turns, :word, :agent, :generation_boundary}
        )
    )
  end
end
