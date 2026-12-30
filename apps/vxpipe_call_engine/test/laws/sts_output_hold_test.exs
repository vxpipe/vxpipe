defmodule Vxpipe.CallEngine.SpeechToSpeech.OutputHoldLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.Output
  alias Vxpipe.CallEngine.Provider.MorseCodeSTS.Session, as: Morse
  alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.TransferHold
  alias Vxpipe.CallEngine.Speech.STSControl
  alias Vxpipe.Providers.Google.STSOutput
  @moduletag :laws

  # The provider has matched the sole pending transfer. Runtime checks
  # also require an idle channel and the exact admitted tool in the room.
  laws "a pending transfer cannot excuse buffered audio or other native work" do
    law(clean(), expects: Morse.transfer_ready?(false, false, true))
    law(buffered(), expects: not Morse.transfer_ready?(true, false, true))
    law(decoding(), expects: not Morse.transfer_ready?(false, true, true))
    law(busy(), expects: not Morse.transfer_ready?(false, false, false))
  end

  # These checks model the room's first gate. The connection, actor and
  # tool identities and the provider proof are checked in room tests.
  laws "only a new transfer can preserve an activity controller" do
    law(fresh(), expects: TransferHold.new_transfer?(:transfer, true, true))
    law(policy(), expects: not TransferHold.new_transfer?(:policy, true, true))
    law(overlap(), expects: not TransferHold.new_transfer?(:transfer, false, true))
    law(recovering(), expects: not TransferHold.new_transfer?(:transfer, true, false))
  end

  # The consumer and operation were authorized by the channel. The task
  # must still observe a live allocation and time remaining on the command.
  laws "a deferred provider control cannot start after expiry or revocation" do
    law(before_deadline(), expects: STSControl.admit(true, 99, 100) == :ok)
    law(at_deadline(), expects: STSControl.admit(true, 100, 100) == {:error, :command_timeout})
    law(expired(), expects: STSControl.admit(true, 101, 100) == {:error, :command_timeout})
    law(revoked(), expects: STSControl.admit(false, 99, 100) == {:error, :closed})
  end

  # Given an active response and validated provider descriptor, the decision
  # concerns only the provider command. Controller tests cover sink and credits.
  laws "only a reversible hold may opt out of an engine-requested cancellation" do
    law(drain_hold(),
      expects: Output.request_interrupt?(:hold, %{descriptor: %{output_on_hold: :drain}}) == false
    )

    law(interrupt_hold(),
      expects:
        Output.request_interrupt?(:hold, %{descriptor: %{output_on_hold: :interrupt}}) == true
    )

    law(explicit(),
      expects:
        Output.request_interrupt?(:request_interrupt, %{descriptor: %{output_on_hold: :drain}}) ==
          true
    )

    law(default(), expects: Output.request_interrupt?(:request_interrupt, %{}) == true)

    law(omitted(),
      expects: Output.request_interrupt?(:hold, %{descriptor: %{output_on_hold: nil}}) == true
    )

    law(no_echo(), expects: Output.request_interrupt?(:provider_reported, %{}) == false)
  end

  # Distinct atoms model opaque turn references. A channel grant can change
  # before the wire boundary, so generation end alone cannot release the drain.
  laws "only the held wire can suppress media, until its model boundary" do
    law(stale_turn(),
      expects:
        STSOutput.drain_held(
          %{response_start?: true, responses: %{wire: :new}, draining_turn: nil},
          :old
        ) ==
          %{response_start?: true, responses: %{wire: :new}, draining_turn: nil}
    )

    law(audio(),
      expects: STSOutput.route_event(%{draining_turn: :old}, {:audio, :pcm}) == :discard
    )

    law(text(),
      expects:
        STSOutput.route_event(%{draining_turn: :old}, {:output_transcript, :text}) == :discard
    )

    law(generation(),
      expects:
        STSOutput.route_event(%{response_start?: true, draining_turn: :old}, :generation_complete) ==
          {:deliver, %{response_start?: true, draining_turn: :old}}
    )

    law(early_stop(),
      expects:
        STSOutput.route_event(
          %{
            response_start?: false,
            draining_turn: :old,
            output: %{turn_ref: :old, generation_done?: false}
          },
          :interrupted
        ) == :finish_drain
    )

    law(late_stop(),
      expects:
        STSOutput.route_event(
          %{
            response_start?: false,
            draining_turn: :old,
            output: %{turn_ref: :new, generation_done?: false}
          },
          :interrupted
        ) == :discard
    )

    law(boundary(),
      expects:
        STSOutput.route_event(%{draining_turn: :old}, {:turn_complete, :idle}) ==
          {:deliver, %{draining_turn: nil}}
    )

    law(next_turn(),
      expects:
        STSOutput.route_event(%{draining_turn: nil}, {:audio, :pcm}) ==
          {:deliver, %{draining_turn: nil}}
    )
  end
end
