defmodule Vxpipe.Gateway.Media.OutputFailure do
  @moduledoc false

  # Both workers are temporary. Once the owner has the failure, shut down
  # without making process monitors wait for a synchronous OTP crash report.
  def stop(state, source) do
    {message, reason} = shutdown(source)
    send(state.owner, message)
    {:stop, reason, state}
  end

  def shutdown({:native, cause}), do: unavailable({:audio_output, cause})
  def shutdown(:arbiter), do: unavailable(:audio_output)

  defp unavailable(detail),
    do: {{:vxpipe_connection_unavailable, detail}, {:shutdown, :audio_output_unavailable}}
end
