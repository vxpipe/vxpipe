defmodule Vxpipe.Providers.ElevenLabs.RealtimeSession do
  @moduledoc "ElevenLabs Realtime speech-to-speech with provider-native turn detection."
  @behaviour Vxpipe.CallEngine.Speech.STSProvider
  alias Vxpipe.CallEngine.Speech.Realtime.Session
  alias Vxpipe.Providers.ElevenLabs.{Realtime, RealtimeAPI}

  @impl true
  defdelegate models(), to: Realtime
  @impl true
  def configure(options), do: Session.configure(:elevenlabs, Realtime, options)
  @impl true
  def start_link(options), do: Session.start_link(:elevenlabs, Realtime, RealtimeAPI, options)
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
