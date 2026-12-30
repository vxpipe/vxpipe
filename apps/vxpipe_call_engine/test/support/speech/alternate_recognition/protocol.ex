defmodule Vxpipe.CallEngine.Speech.AlternateRecognition.Protocol do
  @moduledoc """
  Same simulated connection and session for every guest recognizer. Use a
  separate private config type for each supported model settings contract.
  """

  defmacro __using__(input: input) do
    quote do
      alias Vxpipe.CallEngine.Speech.AlternateRecognition

      @derive {Inspect, only: [:model]}
      defstruct [:model, :public, :api_key, :speech_ref]

      def speech_protocol,
        do: %{AlternateRecognition.speech_protocol() | input: unquote(input)}

      def new(options), do: AlternateRecognition.prepare(__MODULE__, options)
      defdelegate settings(config), to: AlternateRecognition
    end
  end
end
