defmodule Vxpipe.CallEngine.RoomAuthority.AgentClipsLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.AgentClips
  @moduletag :laws

  # These symbols stand for the exact activation, frame identity and output
  # sink. The room separately resolves the current process and policy.
  @origin %{
    activation: :first,
    connection: :call,
    listener: :caller,
    sink: :sink,
    frame: :frame,
    generation: 1
  }
  @owner %{activation_id: :first, input_handle: %{identity: :frame}}
  @connection {:call, %{participant_id: :caller, output_sink: :sink}}
  @moved {:call, %{participant_id: :caller, output_sink: :other}}
  @different {:call, %{participant_id: :other, output_sink: :sink}}
  @new_owner %{@owner | activation_id: :second}
  @new_handle %{@owner | input_handle: %{identity: :other}}

  laws "a retired turn can publish only to its own listener and playout generation" do
    law(original(), expects: AgentClips.same_output?(@origin, @owner, @connection, 1))
    law(reactivated(), expects: not AgentClips.same_output?(@origin, @new_owner, @connection, 1))
    law(replaced(), expects: not AgentClips.same_output?(@origin, @new_handle, @connection, 1))
    law(new_output(), expects: not AgentClips.same_output?(@origin, @owner, @connection, 2))
    law(moved(), expects: not AgentClips.same_output?(@origin, @owner, @moved, 1))
    law(different(), expects: not AgentClips.same_output?(@origin, @owner, @different, 1))
  end

  # Live cancellation can retain a pending acceptance without blocking the
  # room. Expiry and forced retirement have their own bounded teardown.
  laws "only an outstanding live acknowledgement can defer a cancelled result" do
    law(pending(), expects: AgentClips.wait_for_input?(false, {:error, :revoked}, true, 1))
    law(closed(), expects: not AgentClips.wait_for_input?(false, {:error, :revoked}, false, 1))
    law(expired(), expects: not AgentClips.wait_for_input?(false, {:error, :revoked}, true, 0))
    law(forced(), expects: not AgentClips.wait_for_input?(true, {:error, :revoked}, true, 1))
    law(evicted(), expects: not AgentClips.wait_for_input?(false, {:error, :timeout}, true, 1))
  end
end
