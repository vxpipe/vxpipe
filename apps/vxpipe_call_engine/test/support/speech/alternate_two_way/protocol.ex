defmodule Vxpipe.CallEngine.Speech.AlternateTwoWay.Protocol do
  @moduledoc "Test-only transport. Sessions exchange setup, acknowledgment and input with the test process."

  defmacro __using__(_) do
    quote do
      alias Vxpipe.CallEngine.Speech.{AlternateTwoWay, Offering, STSProvider, TwoWay}
      @behaviour STSProvider

      @derive {Inspect, only: [:model]}
      defstruct [:model, :api_key, :public, :speech_ref, :wire, :system_prompt, :tools]

      def offerings, do: AlternateTwoWay.entries(__MODULE__)

      def speech_protocol,
        do:
          TwoWay.protocol(__MODULE__, %{
            named: AlternateTwoWay,
            extended: AlternateTwoWay,
            account: AlternateTwoWay
          })

      def public_settings(_, public), do: public
      def new(options), do: AlternateTwoWay.prepare(__MODULE__, options)
      def settings(config), do: config.public

      def activate(config, activation, tools),
        do: %{config | system_prompt: activation.system_prompt, tools: tools}

      def validate(config) do
        if Offering.upstream(__MODULE__, config.model) == config.wire and
             config.api_key == "guest-key", do: :ok, else: {:error, :invalid_configuration}
      end

      @impl true
      def models, do: Offering.models(__MODULE__)
      @impl true
      def configure(options), do: AlternateTwoWay.configure(__MODULE__, options)
      @impl true
      def start_link(options), do: STSProvider.start_link(AlternateTwoWay, options)
      @impl true
      def push_audio(pid, audio), do: submit_input(pid, make_ref(), {:audio, audio})
      @impl true
      def submit_input(pid, context, command), do: GenServer.call(pid, {:input, context, command})
      @impl true
      def push_text(_, _, _), do: {:error, :unsupported_operation}
      @impl true
      def platform_event(pid, ref, event),
        do: submit_input(pid, make_ref(), {:platform_event, ref, event})

      @impl true
      def begin_opening(pid, ref, opening),
        do: submit_input(pid, make_ref(), {:opening, ref, opening})

      @impl true
      def send_tool_result(_, _, _), do: {:error, :unsupported_operation}
      @impl true
      def input_activity(pid, boundary), do: submit_input(pid, make_ref(), {:activity, boundary})
      @impl true
      def set_input_hold(_, _), do: :ok
      @impl true
      def interrupt(_, _), do: :ok
      @impl true
      def close(pid), do: GenServer.stop(pid, :normal, 5_000)
    end
  end
end
