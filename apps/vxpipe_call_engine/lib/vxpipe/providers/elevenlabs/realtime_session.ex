defmodule Vxpipe.Providers.ElevenLabs.RealtimeSession do
  @moduledoc "ElevenLabs Realtime speech-to-speech with provider-native turn detection."
  @behaviour Vxpipe.CallEngine.Speech.STSProvider
  alias Vxpipe.CallEngine.Speech.Realtime.{Configuration, Session}
  alias Vxpipe.CallEngine.Speech.TwoWay
  alias Vxpipe.Providers.ElevenLabs.{Realtime, RealtimeAPI}

  @impl true
  defdelegate models(), to: Realtime

  defdelegate offerings(), to: Realtime
  def profile, do: Configuration.profile(Realtime, 24_000)
  @impl true
  def configure(options) do
    with {:ok, offer} <- Realtime.offering(options), do: TwoWay.configure(offer, options)
  end

  @impl true
  def start_link(options), do: Session.start_link(__MODULE__, Realtime, RealtimeAPI, options)
  @impl true
  defdelegate submit_input(pid, context, operation), to: Session
  @impl true
  defdelegate push_audio(pid, audio), to: Session
  @impl true
  defdelegate push_text(pid, ref, text), to: Session
  @impl true
  defdelegate input_activity(pid, boundary), to: Session
  @impl true
  defdelegate input_quiescent?(pid), to: Session
  @impl true
  defdelegate interrupt(pid, turn), to: Session
  @impl true
  defdelegate close(pid), to: Session
end
