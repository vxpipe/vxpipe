defmodule Vxpipe.Providers.FishAudio.RealtimeSession do
  @moduledoc "Fish Audio Realtime speech-to-speech with provider-native turn detection."
  @behaviour Vxpipe.CallEngine.Speech.STSProvider
  alias Vxpipe.CallEngine.Speech.Realtime.Session
  alias Vxpipe.Providers.FishAudio.Realtime

  @impl true
  defdelegate models(), to: Realtime
  @impl true
  def configure(options), do: Session.configure(:fish_audio, Realtime, options)
  @impl true
  def start_link(options), do: Session.start_link(:fish_audio, Realtime, Realtime, options)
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
