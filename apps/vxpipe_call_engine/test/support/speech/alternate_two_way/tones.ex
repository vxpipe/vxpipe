defmodule Vxpipe.CallEngine.Speech.AlternateTwoWay.Tones do
  @moduledoc "Unregistered tone host using the same codec, a different identity and narrower limits."
  @behaviour Vxpipe.CallEngine.Speech.STSProvider

  alias Vxpipe.CallEngine.Provider.MorseCodeSTS.Session, as: Native
  alias Vxpipe.CallEngine.Speech.{LocalBinding, Models, Offering, TwoWay}
  alias Vxpipe.Providers.MorseCode.{STS, STSSession}

  def offerings do
    entry =
      Offering.entry("morse", Models.MorseSTS, :local, true,
        controls: ["provider"],
        sample_rates: [16_000]
      )

    Offering.direct(:sts, :guest, __MODULE__, [entry])
  end

  def profile, do: %{STSSession.profile() | protocol: __MODULE__}

  def speech_protocol do
    auth = %LocalBinding{
      key: {:guest, "morse", Models.MorseSTS, :local},
      implementation: Native,
      usage_model: "morse"
    }

    %{STS.speech_protocol() | auth: auth, session: __MODULE__, profile: profile()}
  end

  defdelegate settings(value), to: STS
  def new(options), do: configure(options)

  @impl true
  def models, do: Offering.models(__MODULE__)

  @impl true
  def configure(options) do
    with {:ok, offer} <- Offering.for_options(__MODULE__, options, "morse"),
         do: TwoWay.configure(offer, options)
  end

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
  defdelegate interrupt(pid, turn_ref), to: Native

  @impl true
  defdelegate send_tool_result(pid, call_ref, result), to: Native

  @impl true
  defdelegate close(pid), to: Native
end
