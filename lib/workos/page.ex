# @oagen-ignore-file

defmodule WorkOS.Page do
  @moduledoc """
  A single page of results with lazy auto-pagination.

  Use `WorkOS.Page.stream/1` to lazily iterate every item across all pages.
  """

  defstruct [:data, :list_metadata, :fetch_next]

  @type t(item) :: %__MODULE__{
          data: [item],
          list_metadata: map() | nil,
          fetch_next: (String.t() -> {:ok, t(item)} | {:error, term()}) | nil
        }

  @doc false
  @spec from_map(
          map(),
          String.t(),
          (term() -> term()),
          (String.t() -> {:ok, t(term())} | {:error, term()}) | nil
        ) ::
          t(term())
  def from_map(body, data_key, cast_item, fetch_next) when is_map(body) do
    %__MODULE__{
      data: body |> Map.get(data_key, []) |> cast_data(cast_item),
      list_metadata: body["list_metadata"] || body["listMetadata"],
      fetch_next: fetch_next
    }
  end

  def from_map(body, _data_key, _cast_item, fetch_next) do
    %__MODULE__{data: List.wrap(body), list_metadata: nil, fetch_next: fetch_next}
  end

  defp cast_data(values, fun) when is_list(values), do: Enum.map(values, fun)
  defp cast_data(_other, _fun), do: []

  @doc false
  @spec next_params(map() | keyword(), String.t(), String.t()) :: map()
  def next_params(params, cursor_key, cursor) do
    params
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> Map.put(cursor_key, cursor)
  end

  @doc "The cursor for the next page, or nil when this is the last page."
  @spec after_cursor(t(term())) :: String.t() | nil
  def after_cursor(%__MODULE__{list_metadata: meta}) when is_map(meta), do: meta["after"]
  def after_cursor(%__MODULE__{}), do: nil

  @doc "Whether another page is available."
  @spec has_more?(t(term())) :: boolean()
  def has_more?(%__MODULE__{} = page), do: after_cursor(page) != nil

  @doc """
  Lazily streams every item across all pages, fetching pages on demand.

  Stops if a page fetch fails; use explicit pagination when you need to
  distinguish errors from the end of the collection.
  """
  @spec stream(t(item)) :: Enumerable.t() when item: term()
  def stream(%__MODULE__{} = page) do
    Stream.resource(
      fn -> page end,
      fn
        {:next, current} ->
          case next_page(current) do
            nil -> {:halt, nil}
            next -> {next.data, {:next, next}}
          end

        %__MODULE__{} = current ->
          {current.data, {:next, current}}
      end,
      fn _ -> :ok end
    )
  end

  defp next_page(%__MODULE__{fetch_next: fetch_next} = page) when is_function(fetch_next, 1) do
    with cursor when is_binary(cursor) <- after_cursor(page),
         {:ok, %__MODULE__{} = next} <- fetch_next.(cursor) do
      next
    else
      _ -> nil
    end
  end

  defp next_page(%__MODULE__{}), do: nil
end
