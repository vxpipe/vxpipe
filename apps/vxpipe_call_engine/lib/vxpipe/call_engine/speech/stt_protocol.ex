defmodule Vxpipe.CallEngine.Speech.STTProtocol do
  @moduledoc "Trusted wire operations for one recognition offering. The session owns ordering and lifecycle."
  alias Vxpipe.CallEngine.Provider.SpeechToText.Signal

  @callback features() :: map()
  @callback init(module(), pid(), map()) :: {:ok, term()} | {:error, atom()}
  @callback decode(binary(), term()) ::
              {:ok,
               [
                 Signal.t()
                 | {:acknowledged, String.t()}
                 | Vxpipe.CallEngine.Speech.STTSegments.input()
               ], term()}
              | {:error, atom()}
  @callback audio(module(), pid(), binary()) :: :ok | {:error, atom()}
  @callback finalize(module(), pid()) :: :ok | {:error, atom()}
  @callback close(module(), pid()) :: :ok | {:error, atom()}
end
