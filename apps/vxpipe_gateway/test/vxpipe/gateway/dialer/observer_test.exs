defmodule Vxpipe.Gateway.Dialer.ObserverTest do
  use ExUnit.Case, async: true
  alias Vxpipe.Gateway.Dialer.Observer

  test "a cursor closes the subscribe/read race, a replacement releases its predecessor" do
    observer = %Observer{}
    assert {:current, ^observer} = Observer.listen(observer, nil, self())
    assert {{:wait, owner, first}, waiting} = Observer.listen(observer, observer.cursor, self())
    assert owner == self()
    assert {{:wait, _, next}, renewed} = Observer.listen(waiting, observer.cursor, self())
    assert_receive {:dialer_update, ^first}
    assert ^renewed = Observer.release(renewed, first)
    advanced = Observer.changed(renewed)
    assert_receive {:dialer_update, ^next}
    assert advanced.cursor > observer.cursor
    assert {:current, ^advanced} = Observer.listen(advanced, observer.cursor, self())
    assert advanced.listener == nil
    Observer.changed(advanced)
    refute_received {:dialer_update, _}
  end

  test "lost evidence keeps the last permitted activity when a new terminal view is incomplete" do
    last = %{
      updates: [:safe],
      history: :previous,
      dropped: 4,
      rejected: 2,
      latest_fact_sequence: 8,
      call: %{latest_variable_revision: 10}
    }

    view = %{
      updates: [],
      history: :empty,
      dropped: 0,
      rejected: 0,
      latest_fact_sequence: nil,
      call: %{latest_variable_revision: nil, state: :ended}
    }

    assert %{
             history: :previous,
             updates: [:safe],
             call: %{state: :ended, latest_variable_revision: 10}
           } =
             Observer.preserve_last(view, last, nil)

    assert ^view = Observer.preserve_last(view, last, :fresh)
  end

  test "one quiet subscription falls back without leaving a live listener" do
    ref = make_ref()
    assert :ok = Observer.wait({:wait, self(), ref}, 0)
    assert_received {:"$gen_cast", {:release, ^ref}}
  end
end
