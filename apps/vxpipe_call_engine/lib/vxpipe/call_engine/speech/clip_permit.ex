defmodule Vxpipe.CallEngine.Speech.ClipPermit do
  @moduledoc """
  Room authorization for one finite stream. The input owner checks the
  original intervals again immediately before every actual provider call.
  An acknowledged sample counter survives cancellation of that owner.
  """
  alias Vxpipe.CallEngine.MediaPolicy.Authority
  alias Vxpipe.CallEngine.Speech.ClipGrant
  @revoked 1
  @samples 2
  @delivering 3
  @enforce_keys [:grant, :key, :room, :authority, :values]
  @derive {Inspect, only: []}
  defstruct @enforce_keys

  def new(grant, authority),
    do: %__MODULE__{
      grant: grant,
      key: make_ref(),
      room: self(),
      authority: authority,
      values: :atomics.new(3, signed: false)
    }

  def attach(permit), do: send(permit.room, {:vxpipe_sts_clip_input, permit.key, self()})

  def revoke(nil), do: :ok
  def revoke(permit), do: :atomics.put(permit.values, @revoked, 1)
  # Race revocation against the final permission decision only once.
  def settle(permit), do: :atomics.compare_exchange(permit.values, @revoked, 0, 1) == :ok
  def active?(permit), do: :atomics.get(permit.values, @revoked) == 0
  def samples(permit), do: :atomics.get(permit.values, @samples)

  # Only the two atomic references cross into a longer-lived transport.
  # The room, its grant and the authority stay with the finite input owner.
  def dispatch_guard(%__MODULE__{values: values, grant: %{stream: stream}})
      when not is_nil(stream) do
    fn ->
      dispatchable?(
        :atomics.get(values, @revoked),
        ClipGrant.deadline(%{stream: stream}),
        System.monotonic_time(:millisecond)
      )
    end
  end

  @doc false
  def dispatchable?(revoked, deadline, now), do: revoked == 0 and now < deadline

  def allowed?(%__MODULE__{} = permit, deadline) do
    remaining =
      min(deadline, ClipGrant.deadline(permit.grant)) - System.monotonic_time(:millisecond)

    if remaining > 0 and active?(permit) do
      current = Authority.snapshot(permit.authority, min(1_000, remaining))
      ClipGrant.valid?(permit.grant, current) and active?(permit)
    else
      false
    end
  catch
    :exit, _ -> false
  end

  # Only the serialized input owner can hold a provider call. Publish
  # acknowledged samples before releasing that call to a retiring room.
  def delivering?(permit), do: :atomics.get(permit.values, @delivering) == 1

  # A killed input cannot run its after block. The room calls this only
  # on a matching monitor notification for the single input owner.
  def input_down(permit), do: :atomics.put(permit.values, @delivering, 0)

  def deliver(permit, audio, call) do
    :atomics.put(permit.values, @delivering, 1)

    try do
      with true <- active?(permit),
           :ok <- call.() do
        :atomics.add(permit.values, @samples, div(byte_size(audio), 2))
      else
        false -> {:error, :session_failed}
        error -> error
      end
    after
      :atomics.put(permit.values, @delivering, 0)
      unless active?(permit), do: send(permit.room, {:vxpipe_sts_clip_released, permit.key})
    end
  end

  def window(permit, event), do: report(permit, :vxpipe_sts_clip_window, event)
  def segment(permit, event), do: report(permit, :vxpipe_sts_clip_segment, event)

  defp report(nil, _, _), do: :ok

  defp report(permit, kind, event) do
    if samples(permit) > 0 do
      send(
        permit.room,
        {kind, permit.key, event.sequence, event.audio_duration_ms, event.provider_request_id}
      )
    end
  end
end
