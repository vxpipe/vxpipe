defmodule Vxpipe.CallEngine.RoomIncarnationSupervisor.RecordingChildren do
  @moduledoc false

  alias Vxpipe.CallEngine.Archive.Handoff
  alias Vxpipe.CallEngine.{ResolvedCallPlan, RoomMixer, RoomRecording}

  @spec prepare(keyword()) :: {keyword(), [Supervisor.child_spec()]}
  def prepare(options) do
    settings = Keyword.get(options, :recording, enabled: false)

    if Keyword.get(settings, :enabled, false) do
      enable(options, settings)
    else
      {options, []}
    end
  end

  defp enable(options, settings) do
    plan = Keyword.fetch!(options, :plan)
    incarnation_id = Keyword.fetch!(options, :incarnation_id)
    caller = Map.fetch!(plan.participants, plan.entry_caller)
    recording_token = make_ref()

    targets =
      case RoomRecording.Targets.resolve(ResolvedCallPlan.room_participants(plan), settings) do
        {:ok, targets} -> targets
        {:error, :invalid_recording_targets} -> []
      end

    options =
      Keyword.update!(options, :room_mixer, fn mixer_options ->
        mixer_options
        |> Keyword.put(:recording_token, recording_token)
        |> Keyword.put(:recording_caller, caller.participant_id)
        |> Keyword.put(
          :on_recording_exclusion,
          Handoff.exclusion_reporter(options[:archive_handoff])
        )
        |> Keyword.put(
          :maximum_recording_egress_frames,
          Keyword.get(settings, :maximum_egress_frames, 100)
        )
      end)

    recording_options =
      settings
      |> Keyword.drop([:enabled, :maximum_egress_frames])
      |> Keyword.put(:targets, targets)
      |> Keyword.merge(recording_options(plan, incarnation_id, recording_token))
      |> Keyword.put(
        :on_track_open_failure,
        Handoff.recording_failure_reporter(options[:archive_handoff])
      )

    {options, [{RoomRecording, recording_options}]}
  end

  defp recording_options(%ResolvedCallPlan{} = plan, incarnation_id, recording_token) do
    [
      name: RoomRecording.ref(incarnation_id),
      participant_keys:
        Map.new(ResolvedCallPlan.room_participants(plan), fn {key, participant} ->
          {participant.participant_id, key}
        end),
      tenant_id: plan.tenant_id,
      call_id: plan.call_id,
      room_id: plan.room_id,
      incarnation_id: incarnation_id,
      mixer: RoomMixer.ref(incarnation_id),
      recording_token: recording_token
    ]
  end
end
