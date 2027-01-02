defmodule Vxpipe.CallEngine.Speech.InputLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.{ChannelFailure, DirectInput, Input}

  @moduletag :laws

  # The channel has matched the result and verified allocation validity.
  # Only events.awaiting has actually been delivered to this consumer.
  @ready %{
    active?: true,
    finish: :raw,
    descriptor: %{kind: :stt},
    events: %{awaiting: %{kind: :ready, readiness: :provider_acknowledged}}
  }
  laws "a refusal can drain delivered STT readiness before input expiry" do
    law(delivered(), expects: ChannelFailure.drain_ready?(@ready, 1))
    law(expired_ready(), expects: not ChannelFailure.drain_ready?(@ready, 0))
    law(prepared(), expects: not ChannelFailure.drain_ready?(%{@ready | active?: false}, 1))
    law(held(), expects: not ChannelFailure.drain_ready?(%{@ready | finish: :holding_final}, 1))

    law(queued(),
      expects: not ChannelFailure.drain_ready?(%{@ready | events: %{awaiting: nil}}, 1)
    )

    law(local(),
      expects:
        not ChannelFailure.drain_ready?(
          %{@ready | events: %{awaiting: %{kind: :ready, readiness: :initialized}}},
          1
        )
    )
  end

  # Both receivers use the same matched slot. The last argument means
  # previously accepted final or usage evidence remains in the queue.
  @failure {:result, {:error, :session_failed}}
  laws "a stream settles from authority, time and evidence regardless of signal order" do
    law(refusal(),
      expects: ChannelFailure.stream_action(:live, @failure, 1, @ready, false) == :drain
    )

    law(death(), expects: ChannelFailure.stream_action(:live, :down, 1, @ready, false) == :drain)

    law(late_exit(),
      expects: ChannelFailure.stream_action(:live, :down, 0, @ready, false) == :failure
    )

    law(late_ok(),
      expects: ChannelFailure.stream_action(:live, {:result, :ok}, 0, @ready, false) == :failure
    )

    law(watchdog(),
      expects: ChannelFailure.stream_action(:live, :expired, 0, @ready, false) == :failure
    )

    law(evidence(),
      expects: ChannelFailure.stream_action(:live, :expired, 0, @ready, true) == :drain
    )

    law(accepted(),
      expects:
        ChannelFailure.stream_action(:live, {:result, :ok}, 1, @ready, true) == {:reply, :ok}
    )

    law(close_first(),
      expects: ChannelFailure.stream_action(:closed, {:result, :ok}, 1, @ready, true) == :closed
    )

    law(close_down(),
      expects: ChannelFailure.stream_action(:closed, :down, 1, @ready, false) == :closed
    )

    law(close_timer(),
      expects: ChannelFailure.stream_action(:closed, :expired, 0, @ready, true) == :closed
    )

    law(revocation(),
      expects: ChannelFailure.stream_action(:cancelled, :down, 1, @ready, true) == :failure
    )
  end

  laws "a missing channel cannot erase the reason for an admitted stream closing" do
    law(lost(), expects: Input.interruption(true, :cancelled, :exit) == {:error, :session_failed})
    law(stalled(), expects: Input.interruption(true, :closed, :timeout) == {:error, :closed})

    law(other_timeout(),
      expects: Input.interruption(false, :closed, :timeout) == {:error, :session_failed}
    )

    law(other_loss(), expects: Input.interruption(false, :cancelled, :exit) == {:error, :closed})
  end

  # Binding has authenticated the producer and it has opted in. Runtime
  # tests check PID and fresh reference correlation across the mailbox.
  laws "only ordinary streaming recognition can negotiate direct delivery" do
    law(streaming(), expects: Input.streaming_stt?(:stt, nil, false))
    law(finite(), expects: not Input.streaming_stt?(:stt, 20, false))
    law(grant(), expects: not Input.streaming_stt?(:stt, nil, true))
    law(voice(), expects: not Input.streaming_stt?(:sts, nil, false))
    law(synthesis(), expects: not Input.streaming_stt?(:tts, nil, false))
  end

  # Distinct integers stand for fresh references and atoms for separate
  # processes. The receiver advances on dequeue, before the busy decision.
  laws "a direct permit is consumed once and completion belongs to its receiver" do
    law(consume(), expects: DirectInput.advance(1, 1, 2) == {:ok, 2})
    law(replay(), expects: DirectInput.advance(2, 1, 3) == :stale)
    law(unchanged(), expects: DirectInput.advance(1, 1, 1) == :stale)

    law(completion(),
      expects:
        Input.expected_result(%{input_worker: :worker}, %{stream: {:receiver, 2}}) ==
          {:receiver, 2}
    )
  end

  # Allocation validity is sampled by either receiver before delivery. The runtime
  # tests exercise revocation, exact dispatch references and provider results.
  laws "an admitted input still needs live authority and time remaining" do
    law(live(), expects: Input.deliverable?(true, 20, 19))
    law(expired(), expects: not Input.deliverable?(true, 20, 20))
    law(late(), expects: not Input.deliverable?(true, 20, 21))
    law(revoked(), expects: not Input.deliverable?(false, 20, 19))
  end
end
