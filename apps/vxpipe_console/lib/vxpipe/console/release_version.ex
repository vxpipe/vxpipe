defmodule Vxpipe.Console.ReleaseVersion do
  @moduledoc "Reads only the public, single-line stable release number from vxpipe.com."

  @max_bytes 96
  @timeout 5_000

  def fetch(etag, options \\ []) do
    headers = [{"accept", "text/plain"}]
    headers = if etag, do: [{"if-none-match", etag} | headers], else: headers

    [
      url: "https://vxpipe.com/latest-version.txt",
      headers: headers,
      redirect: false,
      retry: false,
      compressed: false,
      decode_body: false,
      receive_timeout: @timeout,
      finch: [
        request_timeout: @timeout,
        pool_timeout: @timeout,
        conn_opts: [transport_opts: [timeout: @timeout]]
      ],
      into: &receive_chunk/2
    ]
    |> Keyword.merge(Keyword.take(options, [:plug]))
    |> Req.get()
    |> decode()
  end

  defp receive_chunk({:data, chunk}, {request, response}) do
    body = response.body || ""

    if byte_size(body) + byte_size(chunk) > @max_bytes do
      {:halt, {request, %{response | body: :too_large}}}
    else
      {:cont, {request, %{response | body: body <> chunk}}}
    end
  end

  defp decode({:ok, %{status: 304}}), do: :not_modified

  defp decode({:ok, %{status: 200, body: body} = response}) when is_binary(body) do
    with [type] <- Req.Response.get_header(response, "content-type"),
         ["text/plain" | _] <- String.split(type, ";", parts: 2),
         [] <- Req.Response.get_header(response, "content-encoding"),
         [_, version] <- Regex.run(~r/\A(\d+\.\d+\.\d+)(?:\r?\n)?\z/, body),
         {:ok, _} <- Version.parse(version) do
      {:ok, version, validator(response)}
    else
      _ -> :unavailable
    end
  end

  defp decode(_other), do: :unavailable

  defp validator(response) do
    case Req.Response.get_header(response, "etag") do
      [etag] when byte_size(etag) in 1..1024 -> etag
      _ -> nil
    end
  end
end
