defmodule Vxpipe.Providers.Deepgram.STTSession do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.STTProvider

  alias Vxpipe.CallEngine.Speech.STTStream
  alias Vxpipe.Providers.Deepgram.{Flux, Recognition, STTSocket}

  defdelegate offerings(), to: Recognition
  defdelegate selection(model, languages), to: Recognition
  defdelegate prepare(options, credential), to: Flux
  defdelegate public_options(config), to: Flux
  defdelegate standalone?(config), to: Flux
  defdelegate connection_options(config), to: Flux
  def wire_module, do: STTSocket

  @impl true
  defdelegate models(), to: Recognition

  @impl true
  defdelegate configure(options), to: Recognition

  @impl true
  def start_link(options), do: STTStream.start_link(__MODULE__, options)

  @impl true
  defdelegate push_audio(pid, audio), to: STTStream

  @impl true
  defdelegate input_activity(pid, event), to: STTStream

  @impl true
  defdelegate close(pid), to: STTStream
end
