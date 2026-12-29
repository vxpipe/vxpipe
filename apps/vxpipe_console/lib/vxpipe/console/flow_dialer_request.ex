defmodule Vxpipe.Console.FlowDialerRequest do
  @moduledoc "Exact request bodies for the private editor session. The caller binding is server-owned."

  alias ExWebRTC.SessionDescription
  alias Vxpipe.Gateway.Dialer

  @fields %{
    "prepare" => [],
    "start" => ~w(request_id),
    "renew" => ~w(request_id),
    "status" => ~w(request_id),
    "offer" => ~w(request_id sdp),
    "stop" => ~w(request_id reason),
    "leave" => ~w(request_id reason),
    "press" => ~w(request_id run_id command_id sequence activation_id key),
    "key_status" => ~w(request_id command_id),
    "observe" => ~w(request_id cursor),
    "discard" => ~w(request_id)
  }

  def decode(op, %{"editor" => editor, "revision" => revision} = body)
      when is_map_key(@fields, op) do
    request = Map.drop(body, ["editor", "revision"])
    required = Map.fetch!(@fields, op)

    if exact?(
         length(required),
         map_size(request),
         Enum.all?(required, &Map.has_key?(request, &1))
       ) and
         valid_id?(op, request) do
      {:ok, editor, revision, request}
    else
      {:error, :invalid_request}
    end
  end

  def decode(_, _), do: {:error, :invalid_request}

  @doc false
  def exact?(expected, actual, present), do: expected == actual and present

  defp valid_id?("prepare", _), do: true
  defp valid_id?(_, %{"request_id" => id}), do: is_binary(id) and byte_size(id) == 36
  defp valid_id?(_, _), do: false

  def execute(scope, "prepare", _, options), do: Dialer.prepare(scope, options)

  def execute(scope, "start", %{"request_id" => id}, options),
    do: Dialer.start(scope, id, options)

  def execute(scope, "renew", %{"request_id" => id}, options),
    do: Dialer.renew(scope, id, options)

  def execute(scope, "status", %{"request_id" => id}, options),
    do: Dialer.status(scope, id, options)

  def execute(scope, "discard", %{"request_id" => id}, options),
    do: Dialer.discard(scope, id, options)

  def execute(scope, "offer", %{"request_id" => id, "sdp" => sdp}, options),
    do: Dialer.offer(scope, id, %SessionDescription{type: :offer, sdp: sdp}, options)

  def execute(scope, "stop", %{"request_id" => id, "reason" => reason}, options)
      when reason in ["hangup", "cancelled"] do
    Dialer.stop(scope, id, if(reason == "hangup", do: :hangup, else: :cancelled), options)
  end

  def execute(scope, "leave", %{"request_id" => id, "reason" => reason}, options)
      when reason in ["hangup", "cancelled"] do
    Dialer.leave(scope, id, if(reason == "hangup", do: :hangup, else: :cancelled), options)
  end

  def execute(scope, "press", %{"request_id" => id} = request, options) do
    Dialer.press(
      scope,
      id,
      %{
        run_id: request["run_id"],
        command_id: request["command_id"],
        sequence: request["sequence"],
        activation_id: request["activation_id"],
        key: request["key"]
      },
      options
    )
  end

  def execute(scope, "key_status", %{"request_id" => id, "command_id" => command}, options)
      when is_binary(command) and byte_size(command) in 38..47,
      do: Dialer.key_status(scope, id, command, options)

  def execute(scope, "observe", %{"request_id" => id, "cursor" => cursor}, options),
    do: Dialer.observe(scope, id, cursor, options)

  def execute(_, _, _, _), do: {:error, :invalid_request}
end
