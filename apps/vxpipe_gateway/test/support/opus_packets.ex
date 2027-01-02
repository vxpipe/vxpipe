defmodule Vxpipe.Gateway.TestOpusPackets do
  @moduledoc false

  alias Membrane.Opus.Encoder.Native

  def encode(count, samples \\ 960, channels \\ 1) do
    encoder = Native.create(48_000, channels, 2048, -1000, 3001)

    for n <- 1..count do
      signal =
        for i <- 1..(samples * channels),
            into: <<>>,
            do: <<round(9000 * :math.sin(i * 0.05 + n))::little-signed-16>>

      {:ok, payload} = Native.encode_packet(encoder, signal, samples)
      payload
    end
  end
end
