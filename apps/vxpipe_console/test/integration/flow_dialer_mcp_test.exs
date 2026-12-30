defmodule Vxpipe.Console.Integration.FlowDialerMCPTest do
  use Vxpipe.Console.Test.SavedMCPRuntimeCase, async: false
  import Vxpipe.Console.Test.FlowDialer, except: [source: 0, connect: 3]

  alias Vxpipe.AgentRuntime.{ModelResponse, ToolCall}
  alias Vxpipe.Console.FlowDialerJSON
  alias Vxpipe.Console.Test.SavedMCPWireConnectionProvider
  alias Vxpipe.Gateway.Dialer
  alias Vxpipe.Persistence.MCP.ConnectionStore
  alias Vxpipe.Persistence.Repo
  alias Vxpipe.Persistence.Schema.Call

  @moduletag wire_tool: __MODULE__
  @moduletag hold_mcp_stream: true, observe_mcp_stream_close: true

  def wire_tool do
    tickets = start_supervised!({Agent, fn -> [] end}, id: :tickets)

    create = fn %{"customer_id" => customer} ->
      Agent.update(tickets, &[customer | &1])
      "opened ticket"
    end

    {tool("create_ticket"), create, tickets}
  end

  setup c do
    configure_admission(c.options)

    options =
      Keyword.put(c.options, :remote_mcp_connection_provider, SavedMCPWireConnectionProvider)

    input =
      source(c.connection.id)
      |> Map.put(:name, "Create ticket")
      |> put_in([:participants, "assistant", :first_message], %{mode: "generated"})
      |> put_in([:participants, "assistant", :tools], %{
        "records__create_ticket" => %{
          type: "mcp",
          integration: c.connection.id,
          tool: "create_ticket"
        }
      })

    %{c | options: options} |> with_editor() |> saved(input)
  end

  test "a saved tool changes the remote system once and closes its exact session on hangup", c do
    %{session: session} = active = create_ticket(c)
    hangup(c, active)
    assert_receive {:remote_mcp_wire_delete, [^session]}, 3_000
    assert_receive {:remote_mcp_wire_deleted, [^session]}, 3_000
    refute_received {:remote_mcp_wire_delete, _}
  end

  test "revocation prevents a second submission and closes the stream without reusing the grant",
       c do
    %{next: next} = active = create_ticket(c)
    assert {:ok, _} = ConnectionStore.revoke(c.context, c.tenant, c.connection.id, 1)
    send_tool(next, "after-revocation", "C43")
    assert_receive {:test_agent_runtime_stream, _, denied}, 5_000

    assert tool_outcome(denied, "after-revocation", "records__create_ticket") == %{
             "status" => "failed"
           }

    hangup(c, active)
    refute_received {:remote_mcp_wire_delete, _}
  end

  test "a revoked saved connection prevents admission before any external request", c do
    {:ok, attempt} = Dialer.prepare(c.scope, c.options)
    assert {:ok, _} = ConnectionStore.revoke(c.context, c.tenant, c.connection.id, 1)
    assert {:error, _} = Dialer.start(c.scope, attempt.id, c.options)
    assert {:error, _} = Dialer.prepare(c.scope, c.options)
    refute_received {:remote_mcp_wire_request, _, _, _}
    refute Repo.exists?(Call)
  end

  @tag hold_mcp_invocation: true
  test "a submitted ticket can finish at the destination after hangup without reopening the room",
       c do
    %{session: session, run: run} = active = submit_ticket(c)
    assert_receive {:remote_mcp_wire_invocation_held, handler, reference, _}, 2_000
    on_exit(fn -> send(handler, {:cancel_remote_mcp_wire_invocation, reference}) end)
    hangup(c, active, [])
    assert_receive {:remote_mcp_wire_delete, [^session]}, 3_000
    assert_receive {:remote_mcp_wire_deleted, [^session]}, 3_000
    {:ok, before_completion} = Dialer.observe(c.scope, run.id, nil, c.options)
    send(handler, {:release_remote_mcp_wire_invocation, reference})
    assert_receive {:remote_mcp_wire_invocation_released, ^reference}, 2_000

    wait_until(
      fn -> Agent.get(c.tool_state, & &1) end,
      fn
        ["C42"] -> :opened
        _ -> nil
      end,
      System.monotonic_time(:millisecond) + 2_000
    )

    assert {:ok, %{media: :ended}} = Dialer.status(c.scope, run.id, c.options)
    {:ok, after_completion} = Dialer.observe(c.scope, run.id, nil, c.options)
    assert after_completion.inspection.history == before_completion.inspection.history
    refute_received {:test_agent_runtime_stream, _, _}
    refute_received {:remote_mcp_wire_session_request, "tools/call", _}
  end

  defp submit_ticket(c) do
    {:ok, attempt} = Dialer.prepare(c.scope, c.options)
    refute_received {:remote_mcp_wire_request, _, _, _}
    {:ok, run} = Dialer.start(c.scope, attempt.id, c.options)
    track(run)
    await(c, run.id, :awaiting_offer)
    refute_received {:remote_mcp_wire_request, "tools/call", _, _}
    {peer, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(c.scope, run.id, offer, c.options)
    Vxpipe.Console.Test.FlowDialer.connect(peer, channel, answer)
    await(c, run.id, :connected)
    assert_receive {:remote_mcp_wire_initialized, session}, 2_000
    assert_receive {:remote_mcp_wire_stream_open, _, stream}, 2_000
    assert_receive {:test_agent_runtime_stream, provider, original}, 5_000
    assert_private_absent(c, original)
    send_tool(provider, "first", "C42")
    assert_receive {:remote_mcp_wire_session_request, "tools/call", [^session]}, 5_000
    %{run: run, peer: peer, channel: channel, stream: stream, session: session}
  end

  defp create_ticket(c) do
    %{run: run} = active = submit_ticket(c)
    assert_receive {:test_agent_runtime_stream, next, outcome}, 5_000
    assert_private_absent(c, outcome)

    assert %{
             "status" => "completed",
             "result" => %{"content" => [%{"type" => "text", "text" => "opened ticket"}]}
           } = tool_outcome(outcome, "first", "records__create_ticket")

    assert Agent.get(c.tool_state, & &1) == ["C42"]
    {:ok, inspection} = Dialer.observe(c.scope, run.id, nil, c.options)
    assert_private_absent(c, FlowDialerJSON.render(inspection))

    Map.put(active, :next, next)
  end

  defp hangup(c, %{run: run, peer: peer, channel: channel, stream: stream}, expected \\ ["C42"]) do
    assert {:ok, _} = Dialer.stop(c.scope, run.id, :hangup, c.options)
    await(c, run.id, :ended)
    assert_receive {:remote_mcp_wire_stream_closed, ^stream, {:error, :closed}}, 3_000
    {:ok, after_call} = Dialer.observe(c.scope, run.id, nil, c.options)
    assert_private_absent(c, FlowDialerJSON.render(after_call))
    assert Agent.get(c.tool_state, & &1) == expected
    refute_received {:remote_mcp_wire_session_request, "tools/call", _}
    refute_received {:ex_webrtc, ^peer, {:data, ^channel, _}}
    refute Repo.exists?(Call)
  end

  defp send_tool(provider, id, customer) do
    {:ok, tool} =
      ToolCall.new(
        id: id,
        name: "records__create_ticket",
        arguments: %{"customer_id" => customer}
      )

    {:ok, response} = ModelResponse.new(text: "", tool_calls: [tool])
    send(provider, {:test_agent_runtime_response, {:ok, response}})
  end
end
