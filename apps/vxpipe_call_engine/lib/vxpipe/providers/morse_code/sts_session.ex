defmodule Vxpipe.Providers.MorseCode.STSSession do
  @moduledoc "Credential-free local Morse STS under the MorseCode provider namespace."

  @behaviour Vxpipe.CallEngine.Speech.STSProvider

  alias Vxpipe.CallEngine.Provider.MorseCodeSTS.Session, as: Native

  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Speech.TwoWay.Profile
  alias Vxpipe.Providers.MorseCode.STS

  defdelegate offerings(), to: STS
  defdelegate selection_only(), to: Vxpipe.Providers.MorseCode.DuplexSTS, as: :offerings

  def profile do
    %Profile{
      protocol: STS,
      readiness: :initialized,
      input_rate: Config.default_sample_rate(),
      output_rate: Config.default_sample_rate(),
      controls: ["provider", "external", "hybrid"],
      endpointing: :provider_gap,
      response_start: :absent,
      shape: :turns,
      settlement: :transcript_end,
      timing: :untimed_control,
      barge_in: :room,
      hold: :stop,
      continuity: :none,
      provenance: :locally_measured,
      reasoning: :native,
      tool_cancellation?: true,
      private_notices?: true
    }
  end

  @impl true
  defdelegate models(), to: STS

  @impl true
  defdelegate configure(options), to: STS, as: :new

  @impl true
  defdelegate start_link(options), to: Native

  @impl true
  defdelegate push_audio(pid, audio), to: Native

  @impl true
  defdelegate push_text(pid, reference, text), to: Native

  @impl true
  defdelegate platform_event(pid, reference, event), to: Native

  @impl true
  defdelegate begin_opening(pid, reference, opening), to: Native

  @impl true
  defdelegate input_activity(pid, boundary), to: Native

  @impl true
  defdelegate caller_input_idle?(pid), to: Native

  @impl true
  defdelegate input_quiescent?(pid), to: Native

  @impl true
  defdelegate transfer_input_quiescent?(pid, ref), to: Native

  @impl true
  defdelegate interrupt(pid, turn_ref), to: Native

  @impl true
  defdelegate send_tool_result(pid, call_ref, result), to: Native

  @impl true
  defdelegate close(pid), to: Native
end
