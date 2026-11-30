# @oagen-ignore-file

defmodule WorkOS.PageTest do
  use ExUnit.Case, async: true

  alias WorkOS.Page

  test "fetches the next page only when enumeration needs it" do
    page = %Page{
      data: [:first, :second],
      list_metadata: %{"after" => "next"},
      fetch_next: fn cursor ->
        send(self(), {:fetch_next, cursor})
        {:ok, %Page{data: [:third]}}
      end
    }

    stream = Page.stream(page)
    assert Enum.take(stream, 1) == [:first]
    refute_received {:fetch_next, _}

    assert Enum.to_list(stream) == [:first, :second, :third]
    assert_received {:fetch_next, "next"}
    refute_received {:fetch_next, _}
  end
end
