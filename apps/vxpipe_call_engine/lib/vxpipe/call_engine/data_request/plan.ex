defmodule Vxpipe.CallEngine.DataRequest.Plan do
  @moduledoc "Checks that each data request action has a pinned, unseeded operator binding."
  alias Vxpipe.CallEngine.Flow.DataRequest
  alias Vxpipe.CallEngine.Speech.ResponsePath
  alias Vxpipe.CallEngine.Tool.DataRequest, as: Action

  def valid?(plan) do
    requests = Map.get(plan, :data_requests, %{})

    owners =
      for {key, %{tools: tools}} <- plan.participants,
          is_map(tools),
          {_, %{action: Action}} <- tools,
          do: key

    Enum.all?(plan.participants, fn {_, owner} ->
      match?(%{tools: tools} when is_map(tools), owner)
    end) and
      is_map(requests) and complete?(plan, requests) and
      Enum.sort(Map.keys(requests)) == Enum.sort(owners) and
      Enum.all?(requests, fn {key, binding} ->
        valid_binding?(binding, plan) and valid_scope?(key, binding, plan)
      end) and
      valid_ownership?(requests, plan)
  end

  defp complete?(_, requests) when requests == %{}, do: true

  defp complete?(%{call_variables: %{sections: sections}, participants: participants}, _)
       when is_map(sections) do
    Enum.all?(participants, fn {_, owner} ->
      match?(
        %{variable_permissions: %{grants: grants}, transfers: transfers}
        when is_map(grants) and is_list(transfers),
        owner
      )
    end)
  end

  defp complete?(_, _), do: false

  defp valid_ownership?(requests, _) when requests == %{}, do: true

  defp valid_ownership?(requests, plan) do
    participants =
      Map.new(plan.participants, fn {key, owner} ->
        case Map.fetch(requests, key) do
          {:ok, binding} ->
            {key,
             %{owner | tools: Map.put(owner.tools, "data_request", %{settings: binding.settings})}}

          _ ->
            {key, owner}
        end
      end)

    DataRequest.validate(participants, plan.call_variables.sections) == :ok
  end

  defp valid_scope?(key, binding, plan) do
    owner = Map.fetch!(plan.participants, key)

    match?(
      %{name: "data_request", type: :platform, action: Action, conversation_mode: :non_blocking},
      owner.tools["data_request"]
    ) and
      voice_path?(owner) and valid_settings?(binding.settings)
  end

  # Call startup validates each selected adapter. A missing selection is
  # legal for other participants, but a requester must be able to resume.
  defp voice_path?(%{
         kind: :agent,
         model_type: type,
         capabilities: %{
           llm: model,
           text_to_speech: voice,
           speech_to_speech: native
         }
       })
       when type in [:llm, :speech_to_speech] do
    DataRequest.accepts_notices?(native) and
      voice?(ResponsePath.resolve(type, native), model != nil, voice != nil, native != nil)
  end

  defp voice_path?(_), do: false

  @doc false
  def voice?(:llm_tts, true, true, false), do: true
  def voice?(:native_speech, false, false, true), do: true
  def voice?(:speech_with_llm, true, false, true), do: true
  def voice?(_, _, _, _), do: false

  defp valid_settings?(settings) do
    DataRequest.settings(
      "data_request",
      :platform,
      "data_request",
      %{settings: Map.from_struct(settings)},
      []
    ) == {:ok, settings}
  end

  defp valid_binding?(
         %{
           flow: %{flow_id: id, name: name} = identity,
           destination: %{
             tenant: tenant,
             id: dest_id,
             revision: revision,
             url: url
           },
           settings: %DataRequest{
             export_approved: true,
             url: url,
             success_field: %{section: section, variable: variable}
           }
         },
         plan
       ) do
    id == plan.flow_id and tenant == plan.tenant_id and is_binary(name) and name != "" and
      is_binary(dest_id) and dest_id != "" and positive?(revision) and identity?(identity, plan) and
      unseeded?(plan.call_variables.sections[section], variable)
  end

  defp valid_binding?(_, _), do: false
  @doc false
  def draft?(dialer, revision, expected),
    do: dialer and positive?(revision) and revision == expected

  defp identity?(%{draft: true, draft_id: revision} = identity, plan) do
    map_size(identity) == 4 and
      draft?(
        Vxpipe.CallEngine.ResolvedCallPlan.dialer?(plan),
        revision,
        Map.get(plan, :flow_revision)
      )
  end

  defp identity?(%{published_version: version} = identity, plan) do
    map_size(identity) == 3 and positive?(version) and
      not Vxpipe.CallEngine.ResolvedCallPlan.dialer?(plan)
  end

  defp identity?(_, _), do: false

  defp unseeded?(%{value: nil}, _), do: true
  defp unseeded?(%{value: value}, name) when is_map(value), do: not Map.has_key?(value, name)
  defp unseeded?(_, _), do: false
  @doc false
  def positive?(value), do: is_integer(value) and value > 0
end
