defmodule Vxpipe.Providers.Google.DuplexMedia do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.Duplex.{BurstResponses, FixedOpening, Output, OutputSegmenter}
  alias Vxpipe.CallEngine.Speech.Event
  alias Vxpipe.Providers.Google.LiveTranscripts

  @bytes_per_ms 32
  @frame_bytes 20 * @bytes_per_ms
  @keepalive :binary.copy(<<0>>, 100 * @bytes_per_ms)
  @gap_ms 800

  def new(channel, opening) do
    {:ok, segmenter} = OutputSegmenter.new(gap_ms: @gap_ms)
    {:ok, bursts} = BurstResponses.new()

    %{
      channel: channel,
      opening: opening,
      early: [],
      opening_tail: <<>>,
      early_bytes: 0,
      segmenter: segmenter,
      retired_segmenter: nil,
      bursts: bursts,
      segments: %{},
      output_gap_ms: @gap_ms,
      output_generation: nil,
      output_timer: nil,
      unanswered?: false,
      ready?: true,
      reseed_attempted?: false,
      fixed_opening: nil,
      verified_opening_ref: nil,
      private_origin: nil,
      pending_reply_context: nil,
      latest_context: nil,
      input: <<>>,
      held?: false,
      transcripts: LiveTranscripts.new()
    }
  end

  def hold(media, held) do
    %{
      media
      | held?: held,
        input: <<>>,
        transcripts: LiveTranscripts.discard(media.transcripts, "user")
    }
  end

  def idle(media) do
    waiting = not is_nil(media.fixed_opening) and LiveTranscripts.model_open?(media.transcripts)

    if Output.burst?(media) and not waiting,
      do: accept(media, {:audio, :binary.copy(<<0, 0>>, @gap_ms * 24)}),
      else: {:ok, media}
  end

  def caller_input?(opening, fixed, held?), do: is_nil(opening) and is_nil(fixed) and not held?

  def input(media, context, pcm) when is_binary(pcm) and rem(byte_size(pcm), 2) == 0 do
    cond do
      not caller_input?(media.opening, media.fixed_opening, media.held?) ->
        {:ok, media}

      byte_size(media.input) + byte_size(pcm) <= 32_000 ->
        {:ok, Output.result_context(%{media | input: media.input <> pcm}, context)}

      true ->
        {:error, :busy}
    end
  end

  def input_ms(bytes), do: div(bytes, @bytes_per_ms)

  def next(%{input: <<>>} = media), do: {@keepalive, media}

  def next(%{input: <<pcm::binary-size(@frame_bytes), rest::binary>>} = media),
    do: {pcm, %{media | input: rest}}

  def next(media) do
    pcm = media.input <> binary_part(@keepalive, 0, @frame_bytes - byte_size(media.input))
    {pcm, %{media | input: <<>>}}
  end

  def opening(%{opening: opening} = media, context, opening) when not is_nil(opening) do
    fixed =
      case opening do
        {:fixed, text} -> FixedOpening.new(media.segmenter, text)
        :generated -> nil
      end

    pending = Enum.reverse(media.early)

    media =
      Output.result_context(
        %{
          media
          | opening: nil,
            early: [],
            early_bytes: 0,
            fixed_opening: fixed,
            pending_reply_context: context
        },
        context
      )

    Enum.reduce_while(pending, {:ok, media}, fn item, {:ok, acc} ->
      # All queued packets arrived while caller input was suppressed.
      case consume(acc, item, false) do
        {:ok, next} -> {:cont, {:ok, next}}
        _ -> {:halt, {:error, :failed_opening}}
      end
    end)
  end

  def opening(_, _, _), do: {:error, :unsupported_operation}

  def accept(%{opening: opening} = media, item) when not is_nil(opening) do
    size = media.early_bytes + :erlang.external_size(item)

    if size <= 524_288 and length(media.early) < 512,
      do: {:ok, %{media | early: [item | media.early], early_bytes: size}},
      else: {:error, :opening_timeout}
  end

  def accept(media, item) do
    consume(media, item, caller_input?(media.opening, media.fixed_opening, media.held?))
  end

  defp consume(media, {:audio, pcm}, _) do
    with {:ok, next} <- push_audio(media, pcm), do: {:ok, Output.schedule_idle(next)}
  end

  defp consume(media, {:transcript, event}, caller?) do
    with {:ok, tracks, result} <-
           LiveTranscripts.update(media.transcripts, event, segmenter(media).produced_ms),
         :ok <- verify_stop(media, tracks, result),
         # A caller track can start on provider silence and stop after the greeting.
         tracks = if(caller?, do: tracks, else: LiveTranscripts.discard(tracks, "user")),
         {:ok, next} <- publish(%{media | transcripts: tracks}, result) do
      attach_model(next)
    end
  end

  defp verify_stop(%{fixed_opening: fixed} = media, tracks, :pending) when not is_nil(fixed) do
    if LiveTranscripts.model_open?(media.transcripts) and not LiveTranscripts.model_open?(tracks),
      do: {:error, :empty_opening},
      else: :ok
  end

  defp verify_stop(_, _, _), do: :ok

  defp push_audio(media, <<>>), do: {:ok, media}

  defp push_audio(media, pcm) do
    model? = LiveTranscripts.model_open?(media.transcripts)

    cond do
      model? and not Output.burst?(media) ->
        # A single packet can both open and close a burst. Bind leading words
        # on its first active frame, before consuming the rest of the packet.
        size = min(segmenter(media).config.frame_bytes, byte_size(pcm))
        <<frame::binary-size(^size), rest::binary>> = pcm

        with {:ok, next} <- Output.push_pcm(media, frame),
             {:ok, next} <- attach_model(retire_transcripts(media, next)),
             do: push_audio(next, rest)

      model? and not is_nil(media.fixed_opening) ->
        # A fixed greeting needs the complete transcript before even a matching
        # prefix can cross the playback boundary.
        if byte_size(media.opening_tail) + byte_size(pcm) <= 2 * 1_024 * 1_024,
          do: {:ok, %{media | opening_tail: media.opening_tail <> pcm}},
          else: {:error, :opening_overflow}

      true ->
        with {:ok, next} <- Output.push_pcm(media, pcm),
             do: {:ok, retire_transcripts(media, next)}
    end
  end

  defp attach_model(%{fixed_opening: fixed} = media) when not is_nil(fixed), do: {:ok, media}

  defp attach_model(media) do
    case LiveTranscripts.take_model(media.transcripts, Output.burst?(media)) do
      {_, nil} -> {:ok, media}
      {tracks, fragment} -> Output.fragment(%{media | transcripts: tracks}, fragment)
    end
  end

  defp segmenter(%{fixed_opening: nil} = media), do: media.segmenter
  defp segmenter(media), do: media.fixed_opening.segmenter

  def discarded(media, turn) do
    with {:ok, next} <- Output.discarded(media, turn), do: {:ok, retire_transcripts(media, next)}
  end

  defp retire_transcripts(before, next) do
    if segmenter(before).closed_bursts != segmenter(next).closed_bursts do
      %{next | transcripts: LiveTranscripts.discard(before.transcripts, "model")}
    else
      next
    end
  end

  defp publish(media, :pending), do: {:ok, media}

  defp publish(media, {:user, text, _, _}) do
    ref = make_ref()

    with :ok <- Event.emit(media.channel, :speech_started, turn_ref: ref),
         :ok <-
           Event.emit(media.channel, :input_transcript, turn_ref: ref, text: text, final: true),
         :ok <-
           Event.emit(media.channel, :turn_ended,
             turn_ref: ref,
             text: text,
             endpointing: :provider_semantic
           ),
         do: {:ok, media}
  end

  defp publish(media, {:model, text, _, _}) do
    with {:ok, next} <- Output.fragment(media, %{text: text, timing: :burst}) do
      case next.opening_tail do
        <<>> -> {:ok, Output.schedule_idle(next)}
        pcm -> accept(%{next | opening_tail: <<>>}, {:audio, pcm})
      end
    end
  end
end
