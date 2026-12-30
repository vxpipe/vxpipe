defmodule Vxpipe.Console.ModelPricing.Feed do
  @moduledoc "Bounded conditional reads of the two public pricing snapshots."

  alias Vxpipe.Console.ModelPricing.Catalog

  @feeds %{
    directory: {"https://directory.vxpipe.com/v1/pricing.json", 1_048_576},
    models_dev: {"https://models.dev/experimental/v2.0/api.json?type=chat,decision", 25_165_824}
  }
  @timeout 15_000

  def fetch(source, etag, options \\ []) do
    {url, limit} = Map.fetch!(@feeds, source)
    headers = [{"accept", "application/json"}]
    headers = if etag, do: [{"if-none-match", etag} | headers], else: headers

    [
      url: url,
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
      into: &receive_chunk(&1, &2, limit)
    ]
    |> Keyword.merge(Keyword.take(options, [:plug]))
    |> Req.get()
    |> decode(source, etag)
  end

  # Accumulate chunks once. The shared language catalog can exceed 10 MB.
  defp receive_chunk({:data, chunk}, {request, response}, limit) do
    {left, chunks} = if is_tuple(response.body), do: response.body, else: {limit, []}

    if byte_size(chunk) > left do
      {:halt, {request, %{response | body: :too_large}}}
    else
      {:cont, {request, %{response | body: {left - byte_size(chunk), [chunk | chunks]}}}}
    end
  end

  defp decode({:ok, %{status: 304}}, _source, etag) when is_binary(etag), do: :not_modified

  defp decode({:ok, %{status: 200, body: {_, chunks}} = response}, source, _) do
    with [type] <- Req.Response.get_header(response, "content-type"),
         ["application/json" | _] <- String.split(type, ";", parts: 2),
         [] <- Req.Response.get_header(response, "content-encoding"),
         {:ok, data} <- chunks |> Enum.reverse() |> IO.iodata_to_binary() |> JSON.decode(),
         {:ok, prices} <- Catalog.parse(source, data) do
      {:ok, prices, response_tag(response)}
    else
      _ -> :unavailable
    end
  end

  defp decode(_, _, _), do: :unavailable

  defp response_tag(response) do
    case Req.Response.get_header(response, "etag") do
      [etag] -> validator(etag)
      _ -> nil
    end
  end

  def validator(etag) when is_binary(etag) and byte_size(etag) in 2..1024 do
    if Regex.match?(~r/\A(?:W\/)?"[!#-~]*"\z/, etag), do: etag
  end

  def validator(_), do: nil
end
