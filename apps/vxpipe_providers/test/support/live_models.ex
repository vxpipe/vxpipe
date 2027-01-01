defmodule Vxpipe.Providers.LiveModels do
  @moduledoc "Reviewed, fixed models for the opt-in provider acceptance lane."

  @models %{
    "zenmux" => %{model: "openai/gpt-4o", env: "ZENMUX_API_KEY", specific: %{}},
    "google" => %{model: "gemini-3.5-flash-lite", env: "GEMINI_API_KEY", specific: %{}},
    "openai" => %{model: "gpt-6-luna", env: "OPENAI_API_KEY", specific: %{}},
    "deepseek" => %{
      model: "deepseek-flash",
      env: "DEEPSEEK_API_KEY",
      specific: %{"thinking" => "disabled"}
    },
    "openrouter" => %{
      model: "google/gemini-3.5-flash-lite",
      env: "OPENROUTER_API_KEY",
      specific: %{}
    },
    "mistral" => %{model: "mistral-small-latest", env: "MISTRAL_API_KEY", specific: %{}},
    "fireworks" => %{
      model: "accounts/fireworks/models/nemotron-lightning-3p5-30b-a3b",
      env: "FIREWORKS_API_KEY",
      specific: %{}
    }
  }

  @speech %{
    "zenmux" => %{tts: "google/gemini-3.1-flash-tts-preview", tts_voice: "Puck"},
    "inworld" => %{stt: "inworld/inworld-stt-1", tts: "inworld-tts-2", tts_voice: "Ashley"},
    "sarvam" => %{stt: "saaras:v4", tts: "bulbul:v4-flash", tts_voice: "simran_en_customer"},
    "minimax" => %{tts: "speech-2.8-turbo", tts_voice: "English_expressive_narrator"},
    "mistral" => %{tts: "voxtral-mini-tts-3-0", tts_voice: "voice_447"},
    "soniox" => %{tts: "tts-rt-v2", tts_voice: "Adrian"},
    "fish_audio" => %{
      sts: "realtime-1-mini",
      stt: "transcribe-stream-1",
      tts: "s2.1-pro",
      tts_voice: "9a9cf47702da476aa4629e2506d4a857"
    },
    "google" => %{
      stt: "gemini-3.5-transcribe-live",
      tts: "gemini-3.8-flash-tts",
      tts_lite: "gemini-3.8-flash-lite-tts",
      tts_preview: "gemini-3.1-flash-tts-preview",
      tts_voice: "Puck",
      sts: "gemini-live-1"
    },
    "elevenlabs" => %{
      stt: "scribe_v2_realtime",
      stt_v3: "scribe_v3_live",
      sts_backend: "gemini-3.5-flash-lite",
      sts_tts: "eleven_v4_turbo",
      tts: "eleven_flash_v2_5",
      tts_voice: "JBFqnCBsd6RMkjVDRZzb"
    },
    "assemblyai" => %{
      stt: "assemblyai-stt-3-7-realtime-agent",
      tts: "assemblyai-tts-1",
      tts_voice: "aai-kyla"
    },
    "cartesia" => %{
      stt: "ink-2",
      tts: "sonic-3.6",
      tts_voice: "db6b0ed5-d5d3-463d-ae85-518a07d3c2b4"
    },
    "deepgram" => %{
      stt: "flux-general-multi",
      stt_en: "flux-general-en",
      tts: "flux-haley-en",
      fixture_tts: "aura-2-thalia-en"
    },
    "openai" => %{sts: "gpt-live-1.2", backend: "gpt-6-luna"}
  }

  def conversational_speech,
    do: [
      {"google", "gemini-live-1", :live_gemini},
      {"google", "gemini-4-live", :live_gemini},
      {"google", "gemini-live-duplex-1", :live_gemini},
      {"openai", "gpt-live-1.1", :live_openai},
      {"openai", "gpt-live-1.2", :live_openai},
      {"fish_audio", "realtime-1-mini", :live_fish_audio},
      {"fish_audio", "live-3", :live_fish_audio}
    ]

  def llm(provider), do: Map.fetch!(@models, provider)
  def speech(provider, kind), do: @speech |> Map.fetch!(provider) |> Map.fetch!(kind)
end
