defmodule Vxpipe.Providers.Google.LiveAudio do
  @moduledoc "Gemini Live realtime input audio shared by transcription and speech-to-speech."

  def validate_audio(audio)
      when is_binary(audio) and byte_size(audio) in 2..32_000 and rem(byte_size(audio), 2) == 0,
      do: :ok

  def validate_audio(_audio), do: {:error, :invalid_audio}

  def encode_audio(audio) do
    with :ok <- validate_audio(audio) do
      {:ok,
       JSON.encode!(%{
         "realtimeInput" => %{
           "audio" => %{"data" => Base.encode64(audio), "mimeType" => "audio/pcm;rate=16000"}
         }
       })}
    end
  end
end
