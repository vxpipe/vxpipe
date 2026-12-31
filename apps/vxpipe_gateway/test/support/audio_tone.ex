defmodule Vxpipe.Gateway.TestAudioTone do
  @moduledoc "Detect a dominant tone in a decoded mono PCM frame."

  def tone?(pcm, frequency, sample_rate \\ 48_000) do
    samples = for <<sample::little-signed-16 <- pcm>>, do: sample

    {sine, cosine, energy} =
      samples
      |> Enum.with_index()
      |> Enum.reduce({0.0, 0.0, 0}, fn {sample, index}, {sine, cosine, energy} ->
        angle = 2 * :math.pi() * frequency * index / sample_rate

        {sine + sample * :math.sin(angle), cosine + sample * :math.cos(angle),
         energy + sample * sample}
      end)

    energy > length(samples) * 1_000_000 and
      2 * (sine * sine + cosine * cosine) > 0.7 * length(samples) * energy
  end
end
