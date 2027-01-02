defmodule Vxpipe.CallEngine.Archive.Writer do
  @moduledoc "Persistence-neutral writer invoked outside live room processes."

  @type context :: term()
  @type outcome :: :ok | {:retry, term()} | {:discard, term()}

  @callback write(context(), term()) :: outcome()

  @doc """
  Optionally carry private state between acknowledged writes on one subscriber.
  The first attempt receives nil. Plain :ok, retries and discards leave it unchanged.
  """
  @callback write_stream(context(), term(), term()) :: {:ok, term()} | outcome()
  @optional_callbacks write_stream: 3

  @doc false
  def outcome(:ok, stream, _streaming?), do: {:ok, stream}
  def outcome({:ok, next}, _stream, true), do: {:ok, next}
  def outcome({:retry, reason}, _stream, _streaming?), do: {:retry, reason}
  def outcome({:discard, reason}, _stream, _streaming?), do: {:discard, reason}
  def outcome(_invalid, _stream, _streaming?), do: {:discard, :invalid_writer_outcome}
end
