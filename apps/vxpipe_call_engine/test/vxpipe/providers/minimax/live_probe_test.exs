defmodule Vxpipe.Providers.MiniMax.LiveProbeTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.LiveMiniMaxProbe
  alias Vxpipe.Providers.MiniMax.TTSRequest

  @format %{"audio_sample_rate" => 24_000, "audio_channel" => 1, "audio_format" => "pcm"}
  @subtitle %{text_begin: 0, timestamped_words: [%{word: "Hello", time_begin: 0, time_end: 60}]}

  test "a subtitled first chunk waits for the empty final before reporting its count and format" do
    chunk = %{
      is_final: false,
      data: %{audio: "AABB", subtitle: @subtitle},
      extra_info: Map.put(@format, "unrelated", "do not forward")
    }

    assert {:ok, {:chunk, <<170, 187>>, false, _}} = TTSRequest.decode(JSON.encode!(chunk))
    state = feed(probe(), chunk)
    refute_received {:probe_event, _}

    state = feed(state, %{is_final: false, data: %{audio: "CCDDEEFF"}})
    refute_received {:probe_event, _}
    assert {:ok, {:chunk, "", true}} = TTSRequest.decode(JSON.encode!(%{is_final: true}))
    feed(state, %{is_final: true})

    assert_received {:probe_event, {:audio, 2, timestamp, format}}
    assert is_integer(timestamp)
    assert format == @format
    refute_received {:probe_event, _}
  end

  test "the last chunk can contain the first audio and its word timings" do
    feed(probe(), %{
      is_final: true,
      data: %{audio: "AABBCCDD", subtitle: @subtitle},
      extra_info: @format
    })

    assert_received {:probe_event, {:audio, 4, _, @format}}
    refute_received {:probe_event, _}
  end

  test "untimed audio accepts format metadata on the empty final" do
    state = feed(probe(), %{is_final: false, data: %{audio: "AABB"}})
    feed(state, %{is_final: true, extra_info: @format})
    assert_received {:probe_event, {:audio, 2, _, @format}}
  end

  test "rejection before audio reports the numeric status alone" do
    feed(probe(), %{base_resp: %{status_code: 1008, status_msg: "omit"}})
    assert_received {:probe_failed, 1008}
    refute_received {:probe_event, _}
  end

  test "empty audio or a mismatched reported format cannot pass" do
    feed(probe(), %{is_final: true, extra_info: @format})
    assert_received {:probe_failed, :no_audio}

    feed(probe(), %{
      is_final: true,
      data: %{audio: "AABB"},
      extra_info: %{"audio_sample_rate" => 16_000}
    })

    assert_received {:probe_failed, :invalid_response}
    refute_received {:probe_event, _}
  end

  defp probe, do: LiveMiniMaxProbe.new(self(), 24_000)

  defp feed(state, frame) do
    assert {:ok, state} = LiveMiniMaxProbe.handle_frame({:text, JSON.encode!(frame)}, state)
    state
  end
end
