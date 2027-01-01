defmodule Vxpipe.CallEngine.CutoffModels do
  @moduledoc "Inventory for the opt-in cutoff lane, including explicit unsupported profiles."

  def profiles do
    [
      {"assemblyai", :tts, :word, ~w(assemblyai-tts-1)},
      {"cartesia", :tts, :word, ~w(sonic-3.6 sonic-3.6-2026-08-27 sonic-3.5 sonic-3)},
      {"deepgram", :tts, :receipt, ~w(flux)},
      {"elevenlabs", :tts, :character, ~w(eleven_flash_v2_5 eleven_multilingual_v2)},
      {"fish_audio", :tts, :untimed_socket, ~w(s2.1-pro)},
      {"google", :tts, :untimed_socket,
       ~w(gemini-3.8-flash-tts gemini-3.8-flash-lite-tts gemini-3.1-flash-tts-preview)},
      {"inworld", :tts, :word, ~w(inworld-tts-2)},
      {"minimax", :tts, :word, ~w(speech-2.8-turbo)},
      {"mistral", :tts, :untimed_socket, ~w(voxtral-mini-tts-3-0)},
      {"morse_code", :tts, :untimed_control, ~w(morse)},
      {"morse_code_api", :tts, :untimed_control, ~w(morse_v1)},
      {"rime", :tts, :estimated_word, ~w(coda)},
      {"sarvam", :tts, :untimed_socket, ~w(bulbul:v4-flash)},
      {"soniox", :tts, :character, ~w(tts-rt-v2)},
      {"zenmux", :tts, :untimed_socket, ~w(google/gemini-3.1-flash-tts-preview)},
      {"elevenlabs", :sts, :untimed_final, ~w(eleven_realtime_v1_mini eleven_realtime_v1_max)},
      {"fish_audio", :sts, :untimed_final, ~w(realtime-1-mini)},
      {"smallest_ai", :sts, :untimed_final, ~w(hydra-v1.1)},
      {"fish_audio", :sts, :receipt, ~w(live-3)},
      {"google", :sts, :optional_word, ~w(gemini-3.8-live gemini-4-live gemini-live-1)},
      {"google", :sts, :local_burst, ~w(gemini-live-duplex-1)},
      {"openai", :sts, :fragment, ~w(gpt-live-1 gpt-live-1.1 gpt-live-1.2)},
      {"morse_code", :sts, :untimed_control, ~w(morse)}
    ]
  end

  def hosted(kind) do
    for {provider, ^kind, basis, models} <- profiles(),
        basis in [:receipt, :word, :optional_word, :character, :estimated_word, :fragment],
        model <- models,
        do: {provider, model, basis}
  end
end
