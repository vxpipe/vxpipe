defmodule Vxpipe.CallEngine.Speech.DiagnosticSubscription do
  @moduledoc false
  alias Vxpipe.CallEngine.Diagnostics.CaptureHandoff
  alias Vxpipe.CallEngine.Speech.{Allocation, Channel, Descriptor, Offering}

  @doc """
  Declare support for diagnostic observer and profile messages for this descriptor.
  This pure check runs at setup. The channel separately checks the active consumer,
  generation, readiness and handoff lifetime for each request.
  """
  @callback diagnostic_subscription?(Descriptor.t()) :: boolean()

  def request(allocation, %CaptureHandoff{} = handoff) do
    case GenServer.whereis(Channel.address(allocation)) do
      pid when is_pid(pid) ->
        Process.send(
          pid,
          {:diagnostic_observer_request, allocation.generation, self(), handoff},
          [:nosuspend]
        )

        :ok

      _ ->
        {:error, :unavailable}
    end
  end

  def request_profile(allocation, %CaptureHandoff{} = handoff, canonical \\ nil) do
    case GenServer.whereis(Channel.address(allocation)) do
      pid when is_pid(pid) ->
        Process.send(
          pid,
          {:diagnostic_profile_request, allocation.generation, self(), handoff,
           canonical || allocation.generation},
          [:nosuspend]
        )

        :ok

      _ ->
        {:error, :unavailable}
    end
  end

  # The configured provider has already validated this descriptor. Resolve its
  # declaration outside the channel process, before any handoff exists.
  def supported?(module, %{kind: :stt} = descriptor) do
    Offering.session?(module, __MODULE__) and
      module.diagnostic_subscription?(descriptor) == true
  end

  def supported?(_, _), do: false

  def forward(
        {:diagnostic_observer_request, generation, consumer, %CaptureHandoff{} = handoff},
        state
      )
      when generation == state.allocation.generation and consumer == state.consumer do
    # The live consumer may be a wrapper forwarding its consumer's handoff.
    # Keep the original owner/deadline so wrapper forwarding cannot extend capture.
    if action(:observer, current?(state, handoff), state.diagnostics?) == :forward do
      Process.send(state.producer, {:diagnostic_observer, generation, handoff, self()}, [
        :nosuspend
      ])
    end

    state
  end

  def forward(
        {:diagnostic_profile_request, generation, consumer, %CaptureHandoff{} = handoff,
         canonical},
        state
      )
      when generation == state.allocation.generation and consumer == state.consumer and
             is_reference(canonical) do
    case action(:profile, current?(state, handoff), state.diagnostics?) do
      :forward ->
        Process.send(
          state.producer,
          {:diagnostic_profile, generation, canonical, handoff, self()},
          [:nosuspend]
        )

      :unsupported ->
        CaptureHandoff.offer(handoff, {:provider_profile, canonical, generation, :unsupported})

      :ignore ->
        :ok
    end

    state
  end

  def forward(_invalid, state), do: state

  defp current?(state, handoff) do
    state.active? and state.ready_acked? and Allocation.valid?(state.allocation) and
      CaptureHandoff.current?(handoff)
  end

  @doc false
  def action(:observer, true, true), do: :forward
  def action(:profile, true, true), do: :forward
  def action(:profile, true, false), do: :unsupported
  def action(_, _, _), do: :ignore
end
