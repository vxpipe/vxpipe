defmodule Vxpipe.CallEngine.Speech.LLMReplyTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Speech.LLMReply

  setup do
    generation = make_ref()
    turn = make_ref()
    context = make_ref()
    state = LLMReply.new(generation)
    %{state: state, generation: generation, turn: turn, context: context}
  end

  defp admit(ctx, type, text),
    do: LLMReply.admit(ctx.state, ctx.generation, ctx.turn, ctx.context, type, text)

  test "independent recognition permits punctuation differences only on the played reply", ctx do
    assert {:ok, s, {:infer, reply, _, _}} = admit(ctx, :committed, "hello")
    assert {:ok, s, _} = LLMReply.append(s, reply, 1, :speaker, "Hello world.")
    assert {:ok, s, _} = LLMReply.finish(s, reply)

    assert {:error, :invalid_receipt} =
             LLMReply.receipt(s, reply, :completed, "Hello, world!", 100)

    assert :ignored = LLMReply.recognized(s, make_ref(), "Wrong.")
    assert {:ok, s, :waiting} = LLMReply.played(s, reply, 100)

    assert {:ok, done, {:settle, ^reply, "Hello, world!"}} =
             LLMReply.recognized(s, reply, "Hello, world!")

    assert :ignored = LLMReply.recognized(done, reply, "Late.")

    for invalid <- [nil, "  ", <<255>>, :binary.copy("a", 65_537)] do
      assert {:ok, _, {:settle, ^reply, nil}} = LLMReply.recognized(s, reply, invalid)
    end
  end

  test "early recognized words need positive playback and cannot be replaced by a native receipt",
       ctx do
    assert {:ok, s, {:infer, reply, _, _}} = admit(ctx, :committed, "hello")
    assert {:ok, s, _} = LLMReply.append(s, reply, 1, :speaker, "Generated.")
    assert {:ok, s, _} = LLMReply.finish(s, reply)
    assert {:ok, s, :waiting} = LLMReply.recognized(s, reply, "Heard.")
    assert :ignored = LLMReply.receipt(s, reply, :completed, "Generated.", 20)
    assert {:ok, _, {:settle, ^reply, nil}} = LLMReply.played(s, reply, 0)
    assert {:ok, _, {:settle, ^reply, "Heard."}} = LLMReply.played(s, reply, 20)
  end

  test "early evidence fences new speech but permits interruption before local settlement", ctx do
    for words <- [nil, "Heard."] do
      assert {:ok, s, {:infer, reply, _, _}} = admit(ctx, :committed, "hello")
      assert {:ok, s, _} = LLMReply.append(s, reply, 1, :speaker, "Generated.")
      assert {:ok, s, :waiting} = LLMReply.recognized(s, reply, words)
      assert :ignored = LLMReply.recognized(s, reply, "late")
      assert :ignored = LLMReply.append(s, reply, 2, :speaker, "Too late.")
      assert :ignored = LLMReply.finish(s, reply)

      assert {:error, :awaiting_settlement} =
               admit(%{ctx | state: s, turn: make_ref()}, :committed, "next")

      assert {:ok, stopped, {:cancel, ^reply}} = LLMReply.interrupt(s, reply)
      assert {:ok, done, {:settle, ^reply, ^words}} = LLMReply.played(stopped, reply, 20)
      assert :ignored = admit(%{ctx | state: done}, :committed, "hello")
      assert {:ok, _, {:settle, ^reply, nil}} = LLMReply.played(stopped, reply, 0)
      # A completed local output is terminal even if the provider stopped early.
      assert {:ok, _, {:settle, ^reply, ^words}} = LLMReply.played(s, reply, 20)
    end
  end

  test "abandoning a failed inference releases its slot without admitting the same input again",
       ctx do
    assert {:ok, s, {:infer, reply, _, _}} = admit(ctx, :committed, "hello")
    assert :ignored = LLMReply.abandon(s, make_ref())
    assert {:ok, spoken, _} = LLMReply.append(s, reply, 1, :speaker, "Hello.")
    assert :ignored = LLMReply.abandon(spoken, reply)
    assert {:ok, empty} = LLMReply.abandon(s, reply)
    assert :ignored = admit(%{ctx | state: empty}, :committed, "hello")

    assert {:ok, _, {:infer, _, _, _}} =
             admit(%{ctx | state: empty, turn: make_ref()}, :committed, "next")
  end

  test "one authorized committed turn starts one inference per generation", ctx do
    for kind <- [:interim, :eager, :resumed, :dropped, :backchannel] do
      assert :ignored = admit(ctx, kind, "do not respond")
    end

    assert :ignored = admit(ctx, :committed, " ")
    assert :ignored = admit(%{ctx | turn: "wire-id"}, :committed, "untrusted")
    assert :ignored = admit(%{ctx | generation: make_ref()}, :committed, "stale")
    assert {:ok, s, {:infer, reply, context, "hello"}} = admit(ctx, :committed, "hello")
    assert context == ctx.context
    assert :ignored = admit(%{ctx | state: s}, :committed, "duplicate")

    assert {:error, :awaiting_settlement} =
             admit(%{ctx | state: s, turn: make_ref()}, :committed, "next")

    assert :ignored = LLMReply.append(s, make_ref(), 1, :speaker, "late")
    assert :ignored = LLMReply.append(s, reply, 1, :tool, "private")
    assert :ignored = LLMReply.append(s, reply, 1, :speaker, %{"text" => "private"})

    assert {:ok, s, {:speak, ^reply, "I heard you."}} =
             LLMReply.append(s, reply, 1, :speaker, "I heard you.")

    assert :ignored = LLMReply.append(s, reply, 1, :speaker, "duplicate")
    assert {:error, :out_of_order} = LLMReply.append(s, reply, 3, :speaker, "gap")
    assert {:ok, s, {:finish, ^reply}} = LLMReply.finish(s, reply)
    assert :ignored = LLMReply.finish(s, reply)
    assert :ignored = LLMReply.append(s, reply, 2, :speaker, "late")
    refute inspect(s) =~ "I heard you."
    assert {:ok, s, :waiting} = LLMReply.played(s, reply, 500)

    assert {:ok, s, {:settle, ^reply, "I heard you."}} =
             LLMReply.receipt(s, reply, :completed, "I heard you.", 500)

    assert :ignored = admit(%{ctx | state: s}, :committed, "duplicate")

    assert {:ok, _, {:infer, other, _, _}} =
             admit(%{ctx | state: s, turn: make_ref()}, :committed, "next")

    assert other != reply
  end

  test "interruption fences model text immediately and settles only a locally supported prefix",
       ctx do
    assert {:ok, s, {:infer, reply, _, _}} = admit(ctx, :committed, "hello")
    assert {:ok, s, _} = LLMReply.append(s, reply, 1, :speaker, "One. Two.")
    assert {:ok, s, {:cancel, ^reply}} = LLMReply.interrupt(s, reply)
    assert :ignored = LLMReply.interrupt(s, reply)
    assert :ignored = LLMReply.append(s, reply, 2, :speaker, "late")
    assert :ignored = LLMReply.finish(s, reply)
    assert {:ok, s, :waiting} = LLMReply.receipt(s, reply, :interrupted, "One.", 240)
    assert :ignored = LLMReply.receipt(s, reply, :interrupted, "One. Two.", 240)
    assert {:ok, settled, {:settle, ^reply, "One."}} = LLMReply.played(s, reply, 240)
    assert :ignored = LLMReply.played(settled, reply, 240)
    assert {:ok, _, {:settle, ^reply, nil}} = LLMReply.played(s, reply, 100)
  end

  test "unsolicited provider termination settles even when playback stops first", ctx do
    for status <- [:interrupted, :failed], kind <- [:fixed, :committed] do
      {:ok, s, action} = admit(ctx, kind, "Hello")
      reply = elem(action, 1)

      s =
        if kind == :committed do
          {:ok, writing, _} = LLMReply.append(s, reply, 1, :speaker, "Hello")
          writing
        else
          s
        end

      assert {:ok, first, :waiting} = LLMReply.played(s, reply, 100)
      assert :ignored = LLMReply.append(first, reply, 2, :speaker, "late")
      assert :ignored = LLMReply.finish(first, reply)
      assert {:error, :invalid_receipt} = LLMReply.receipt(first, reply, :completed, "Hello", 100)

      assert {:ok, _, {:settle, ^reply, "Hello"}} =
               LLMReply.receipt(first, reply, status, "Hello", 100)

      assert {:ok, first, :waiting} = LLMReply.receipt(s, reply, status, "Hello", 100)
      assert {:ok, _, {:settle, ^reply, "Hello"}} = LLMReply.played(first, reply, 100)
    end
  end

  test "a completion already in flight can cross cancellation only after finish", ctx do
    {:ok, s, {:speak, reply, _}} = admit(ctx, :fixed, "Welcome")
    {:ok, early, _} = LLMReply.interrupt(s, reply)
    assert {:error, :invalid_receipt} = LLMReply.receipt(early, reply, :completed, "Welcome", 300)
    {:ok, s, _} = LLMReply.finish(s, reply)
    {:ok, s, _} = LLMReply.interrupt(s, reply)
    assert {:ok, s, :waiting} = LLMReply.receipt(s, reply, :completed, "Welcome", 300)
    assert {:ok, _, {:settle, ^reply, nil}} = LLMReply.played(s, reply, 200)
  end

  test "a fixed greeting bypasses inference and private input never becomes spoken text", ctx do
    assert {:ok, s, {:speak, reply, "Welcome"}} = admit(ctx, :fixed, "Welcome")
    assert {:ok, s, {:finish, ^reply}} = LLMReply.finish(s, reply)
    assert {:error, :invalid_receipt} = LLMReply.receipt(s, reply, :completed, "invented", 200)
    assert :ignored = LLMReply.played(LLMReply.new(make_ref()), reply, 200)
    assert {:ok, _, {:infer, _, _, :generated}} = admit(ctx, :generated, nil)
  end
end
