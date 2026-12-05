# @oagen-ignore-file — hand-maintained; keeps one sealed session in more than one cookie.

defmodule WorkOS.Session.Cookie do
  @moduledoc """
  Keeps one sealed session in more than one cookie.

  A browser does not store a cookie that is larger than 4096 bytes. A sealed
  session with a large access token can be larger. An access token with many
  claims is an example. These functions divide a sealed session into chunk
  cookies, and they put the chunks together again.

  The SDK does not read or write HTTP cookies. The application does that. The
  functions are pure: they use no client, no configuration and no network.

    * `split_session_cookie/5` gives the cookies to write and the cookie names
      to delete.
    * `join_session_cookie/2` gives the sealed session from the cookies of a
      request.
    * `session_cookie_names/2` gives each cookie name of the session, for a
      logout.

  ## The cookies of one session

  The application selects the cookie name, for example `"wos-session"`. The
  cookie with this name is the head cookie.

    * If the session fits in one cookie, the head cookie holds the sealed
      session. An application that does not use these functions writes the
      same cookie.
    * If the session does not fit, the head cookie holds a marker of the form
      `chunks-N-T`. `N` is the number of chunks. `T` is a tag: the first 16
      hexadecimal characters of the SHA-256 digest of the sealed session.
    * The chunk cookies have the names `<name>_0` to `<name>_<N-1>`. Their
      values, in the sequence of the numbers, make the sealed session.

  Do not use other cookies with a name of the form `<name>_<digits>`.

  ## The size of a cookie

  The size of a cookie is the size of its name, plus 1 for the `=`, plus the
  size of its value. An ASCII letter, an ASCII digit, `-`, `_` and `.` each
  count as 1 byte. Each other byte counts as 3 bytes, because a cookie writer can
  percent-encode it. Thus the size is the largest number of bytes that the
  cookie can have in a header.

  Plug does not percent-encode a cookie value. For a sealed session, the size
  is then approximately 6 percent larger than the number of bytes in the
  header. Do not increase `max_total_size` to compensate.

  ## How to find `max_total_size`

  The functions do not make the data smaller. The browser sends all cookies of
  the session in one `cookie` request header. The server sends them in
  `set-cookie` response headers. A server or a proxy has limits for these
  headers. A request above the limit fails before the application runs. Then
  the application cannot delete the cookies. Thus the application must give
  `max_total_size`: the largest size that all cookies of the session can have
  together.

  `max_total_size` is the smaller of these two numbers:

    * The request limit. This is the limit of the server and of each proxy for
      a request header. Subtract the size of the other request headers and
      cookies that the limit counts. If the limit counts the full header
      line, also subtract 10 bytes. They are the 8 bytes of the text
      `cookie: ` and the 2 bytes of the line end. Subtract 2 bytes for the
      separator between the session cookies and the other cookies.
    * The response limit. This is the limit of the server and of each proxy
      for the response headers. Subtract the size of the other response
      headers. Subtract 174 bytes for each cookie of the session. The 174
      bytes are the text `set-cookie: `, the line end and 160 bytes of cookie
      attributes. Each cookie that the application deletes adds one more
      `set-cookie` line. The cookie names of the request give the number of
      stale names.

  Get each limit from the configuration of the server. The documentation of
  the server version gives the name of the setting and its default. Do not get
  a limit from a quick test on one computer. A server can accept a larger
  request there than from a network.

  These are the settings of two servers for an HTTP/1.1 request:

    * Bandit 1.15: the `:max_header_length` option in `:http_1_options`. The
      default is 10,000 bytes for one header line, with the header name and
      the line end. Thus the value of the `cookie` header can have 9,990
      bytes.
    * Cowboy 2.21: the `:max_header_value_length` option in the
      `:protocol_options` of `Plug.Cowboy`. The default is 4096 bytes. Cowboy
      can refuse a header value of 4096 bytes, thus use 4095 as the limit.
      With this default, all cookies of a request together must be smaller
      than 4096 bytes. One cookie can have 3936 bytes. Thus chunks give almost
      no more room. Increase the option before the application writes chunks.

  Bandit 1.15 and Cowboy 2.21 have no setting for a limit of the response
  headers. A proxy can have such a limit.

  ## What the application must do

    * Delete each cookie in `stale_names` in the same response that writes
      `cookies`. There are two reasons. The first is the size:
      `max_total_size` counts only the cookies that the function gives. If
      stale chunk cookies stay, the next `cookie` header can be larger than
      the limit of the server. The second is the earlier session: stale chunk
      cookies can be a full copy of the earlier sealed session. If the browser
      later has a head cookie with the marker of that session,
      `join_session_cookie/2` gives the earlier session.
    * Write each cookie of the session with the same attributes: the path, the
      domain, the lifetime and the security attributes. Delete a cookie with
      the path and the domain that it has. A cookie whose name starts with
      `__Host-` or `__Secure-` also needs the `Secure` attribute in the
      deletion. Without that attribute, the browser ignores the deletion. In
      Plug, the option is `secure: true`.
    * Keep the attributes of one cookie at 160 bytes or less. If they are
      larger, decrease `max_cookie_size` by the difference. Plug raises
      `Plug.Conn.CookieOverflowError` for a cookie that is larger than 4096
      bytes with its attributes.
    * Write the cookies with `Plug.Conn.put_resp_cookie/4`. Read them with
      `Plug.Conn.fetch_cookies/2`. Give `conn.req_cookies` to the functions.
      If a cookie writer percent-encodes a value, the cookie reader must
      decode it. A sealed session goes through these two functions of Plug
      with no change.
    * When `split_session_cookie/5` gives an error, write no session cookie.
      The browser then keeps the cookies of the earlier session, and
      `join_session_cookie/2` gives that session again. After a new sign-in,
      delete the cookies of `session_cookie_names/2`. The earlier session can
      be the session of a different user. In other cases, do one of two
      things: delete those cookies, or keep the earlier session.

  ## What the functions do not do

    * They do not make the data smaller, and they do not know the limits of
      the server.
    * They do not write or delete a cookie, and they set no cookie attribute.
    * They do not seal, unseal or verify a session. `join_session_cookie/2`
      does not examine its result. `WorkOS.Session.authenticate/1` does that.
    * The tag is not a signature. It makes sure that the chunk cookies and the
      head cookie are parts of one sealed session.
    * They do not prevent two writes at the same time. Two responses at the
      same time can leave the cookies of two sessions in the browser.
      `join_session_cookie/2` then gives one full session or `nil`. It never
      gives a mix of two sessions. If the result is `nil`, the user must sign
      in again.
    * They do not select between two sets of session cookies. A browser can
      have two sets with different `path` or `domain` attributes. A request
      then has two cookies with one name. `Plug.Conn.fetch_cookies/2` of Plug
      1.20 gives the first of the two, as it does for a session in one cookie.

  ## Deploy sequence

  Use this sequence for an application with more than one instance:

    1. Deploy a version that reads the session with `join_session_cookie/2`.
       This version still writes the session in one cookie. In each response
       that writes or deletes that cookie, it also deletes each other name
       that `session_cookie_names/2` gives. A logout is such a response.
    2. When each instance runs that version, deploy the version that writes
       with `split_session_cookie/5`.

  An instance with an older version cannot read a session in chunks. It reads
  the marker as the sealed session, and `WorkOS.Session.authenticate/1` gives
  the reason `"invalid_session_cookie"`.

  Do not roll back to a version that is older than the version of step 1. Such
  a version writes the head cookie and leaves the chunk cookies. The `cookie`
  header can then be larger than the limit of the server.
  """

  @default_max_cookie_size 3936
  @max_chunks 999
  @separator "_"
  @marker_prefix "chunks-"
  @tag_size 16
  @name_message "name must be a binary that is not empty, with only ASCII letters, " <>
                  "ASCII digits and the characters !#&'*+-.^_`|~"
  @names_message "existing_names must be a list or a map of cookies"
  @cookies_message "cookies must be a map of cookies"

  # An ASCII letter or an ASCII digit.
  defguardp is_alphanumeric(byte)
            when byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9

  # The cookie-name characters of RFC 6265 without `$` and `%`. Some cookie
  # readers change these two characters.
  defguardp is_name_byte(byte) when is_alphanumeric(byte) or byte in ~c"!#&'*+-.^_`|~"

  # The cookie-value characters of RFC 6265.
  defguardp is_value_byte(byte)
            when byte == 0x21 or byte in 0x23..0x2B or byte in 0x2D..0x3A or
                   byte in 0x3C..0x5B or byte in 0x5D..0x7E

  # A cookie writer does not percent-encode these bytes.
  defguardp is_light_byte(byte) when is_alphanumeric(byte) or byte in ~c"-_."

  @typedoc """
  Result of `split_session_cookie/5`.

    * `:cookies` — the cookies to write, as `{name, value}` pairs. If the
      session fits in one cookie, this is one pair with the sealed session.
      If not, the pairs are the chunk cookies and then the head cookie with
      the marker.
    * `:stale_names` — the cookie names to delete: each session cookie name
      in `existing_names` that is not in `:cookies`.
  """
  @type split_result :: %{
          cookies: [{String.t(), String.t()}],
          stale_names: [String.t()]
        }

  @typedoc """
  Reason of an `{:error, reason}` result of `split_session_cookie/5`.

    * `:invalid_name` — the cookie name is not a binary, is empty, or has a
      character that is not valid
    * `:invalid_value` — the value is not a binary, is empty, has a character
      that is not valid, or is a marker
    * `:invalid_max_total_size`, `:invalid_max_cookie_size` — the size is not
      an integer
    * `:max_cookie_size_too_small` — a chunk cookie or the head cookie does
      not fit in `max_cookie_size`
    * `:too_many_chunks` — the session needs more than #{@max_chunks} chunks
    * `:session_too_large` — the cookies together are larger than
      `max_total_size`
  """
  @type split_error ::
          :invalid_name
          | :invalid_value
          | :invalid_max_total_size
          | :invalid_max_cookie_size
          | :max_cookie_size_too_small
          | :too_many_chunks
          | :session_too_large

  @doc """
  Gives the cookies to write for a sealed session, and the cookie names to
  delete.

  ## Arguments

    * `name` — the cookie name of the session. It is not empty. It has only
      ASCII letters, ASCII digits and the characters ``!#&'*+-.^_`|~``.
    * `value` — the sealed session. `WorkOS.Session.seal_session/2`,
      `WorkOS.Session.seal_session_from_auth_response/2` and
      `WorkOS.Session.refresh/2` give such a value. It is not empty, and it is
      not a marker. It has only the cookie-value characters of RFC 6265.
    * `existing_names` — the cookie names of the current request. Give
      `conn.req_cookies` (the keys of the map are the names) or a list of
      names.
    * `max_total_size` — the largest size that all cookies of the session can
      have together. Refer to "How to find `max_total_size`" in the module
      documentation.
    * `max_cookie_size` — the largest size of one cookie. The default is
      #{@default_max_cookie_size}: 4096 minus 160 bytes for the cookie
      attributes. Do not give a number above 4096, because a browser does not
      store such a cookie.

  ## Result

  `{:ok, result}` has the cookies to write and the stale names. Refer to
  `t:split_result/0`. Delete each cookie with a stale name in the same response
  that writes the cookies.

  `{:error, reason}` has no cookies. Refer to `t:split_error/0`. Write no
  session cookie.

  The function raises `ArgumentError` if `existing_names` is not a list or a
  map. A struct is not a map of cookies: before `Plug.Conn.fetch_cookies/2`,
  `conn.req_cookies` is a struct.

  The function ignores each element of `existing_names` that is not a binary.
  Thus a list of `{name, value}` pairs gives no stale names. `Enum.filter/2`
  and `Map.to_list/1` make such a list from a map. Give the map, or give
  `Map.keys/1` of the map.

  ## Example

  The write path of an application that uses Plug:

      @cookie_name "wos-session"
      @cookie_opts [path: "/", http_only: true, secure: true, same_site: "Lax"]

      # `max_total_size` is the number for this application.
      def put_session(conn, sealed_session, max_total_size) do
        conn = Plug.Conn.fetch_cookies(conn)

        case WorkOS.Session.Cookie.split_session_cookie(
               @cookie_name,
               sealed_session,
               conn.req_cookies,
               max_total_size
             ) do
          {:ok, %{cookies: cookies, stale_names: stale_names}} ->
            conn =
              Enum.reduce(stale_names, conn, fn name, conn ->
                Plug.Conn.delete_resp_cookie(conn, name, @cookie_opts)
              end)

            Enum.reduce(cookies, conn, fn {name, value}, conn ->
              Plug.Conn.put_resp_cookie(conn, name, value, @cookie_opts)
            end)

          {:error, _reason} ->
            # The function gives no cookies. This application deletes the
            # session.
            delete_session(conn)
        end
      end
  """
  @spec split_session_cookie(
          String.t(),
          String.t(),
          [String.t()] | %{optional(String.t()) => term()},
          integer(),
          integer()
        ) :: {:ok, split_result()} | {:error, split_error()}
  def split_session_cookie(
        name,
        value,
        existing_names,
        max_total_size,
        max_cookie_size \\ @default_max_cookie_size
      ) do
    existing = names_of!(existing_names)

    with :ok <- check_name(name),
         :ok <- check_value(value),
         :ok <- check_size(max_total_size, :invalid_max_total_size),
         :ok <- check_size(max_cookie_size, :invalid_max_cookie_size),
         {:ok, cookies} <- cookies_for(name, value, max_cookie_size),
         :ok <- check_total_size(cookies, max_total_size) do
      written = Map.new(cookies, fn {cookie_name, _value} -> {cookie_name, true} end)
      {:ok, %{cookies: cookies, stale_names: session_names(name, existing, written)}}
    end
  end

  @doc """
  Gives the sealed session from the cookies of a request, or `nil`.

  `name` is the cookie name of the session. `cookies` is the map of the request
  cookies: `conn.req_cookies` after `Plug.Conn.fetch_cookies/2`.

    * If the head cookie holds a marker, the function reads exactly the chunk
      cookies that the marker names. The result is their values together. The
      result is `nil` if a chunk cookie is absent or empty. The result is also
      `nil` if the values together are not valid UTF-8, or if their tag is not
      the tag in the marker.
    * If the head cookie holds a different value, the result is that value.
    * If the head cookie is absent or empty, the result is `nil`. The function
      does not read chunk cookies that have no head cookie.

  The content of `cookies` comes from the browser, and the function gives no
  error for it. A value that is not a binary is the same as an absent cookie.
  The function raises `ArgumentError` if `name` is not valid, or if `cookies`
  is not a map. A struct is not a map of cookies: before
  `Plug.Conn.fetch_cookies/2`, `conn.req_cookies` is a struct.

  The function does not examine if the result is a sealed session. Give the
  result to `WorkOS.Session.new/3`. For `nil`, `WorkOS.Session.authenticate/1`
  gives the reason `"no_session_cookie_provided"`.

  ## Example

  The read path of an application that uses Plug:

      conn = Plug.Conn.fetch_cookies(conn)

      sealed_session =
        WorkOS.Session.Cookie.join_session_cookie("wos-session", conn.req_cookies)

      client
      |> WorkOS.Session.new(sealed_session, cookie_password)
      |> WorkOS.Session.authenticate()
  """
  @spec join_session_cookie(String.t(), %{optional(String.t()) => term()}) :: binary() | nil
  def join_session_cookie(name, cookies) do
    check_name!(name)
    check_cookies!(cookies)

    case cookie_value(cookies, name) do
      :absent -> nil
      head -> join_head(name, cookies, head, marker(head))
    end
  end

  @doc """
  Gives each cookie name of the session in `existing_names`, for a logout.

  `name` is the cookie name of the session. `existing_names` is the cookie
  names of the current request: `conn.req_cookies` (the keys of the map are the
  names) or a list of names.

  A session cookie name is `name`, or `name`, then `_`, then one or more ASCII
  digits. Each name is in the result one time. For a list, the result keeps the
  sequence of the list. For a map, `Enum.sort/1` gives the sequence of the names.

  The function raises `ArgumentError` if `name` is not valid, or if
  `existing_names` is not a list or a map. A struct is not a map of cookies. The
  function ignores each element that is not a binary. Thus a list of
  `{name, value}` pairs gives an empty list.

  ## Example

  The logout of an application that uses Plug. The deletion uses the options
  of the write:

      @cookie_name "wos-session"
      @cookie_opts [path: "/", http_only: true, secure: true, same_site: "Lax"]

      def delete_session(conn) do
        conn = Plug.Conn.fetch_cookies(conn)

        @cookie_name
        |> WorkOS.Session.Cookie.session_cookie_names(conn.req_cookies)
        |> Enum.reduce(conn, fn name, conn ->
          Plug.Conn.delete_resp_cookie(conn, name, @cookie_opts)
        end)
      end
  """
  @spec session_cookie_names(String.t(), [String.t()] | %{optional(String.t()) => term()}) ::
          [String.t()]
  def session_cookie_names(name, existing_names) do
    check_name!(name)
    session_names(name, names_of!(existing_names), %{})
  end

  # -- Arguments ------------------------------------------------------------

  defp check_name(name) when is_binary(name) and name != "" do
    if name_bytes?(name), do: :ok, else: {:error, :invalid_name}
  end

  defp check_name(_name), do: {:error, :invalid_name}

  # The message does not show `name`. If the arguments of a call are in the
  # wrong sequence, `name` holds the request cookies or a sealed session.
  defp check_name!(name) do
    with {:error, :invalid_name} <- check_name(name) do
      raise ArgumentError, @name_message
    end
  end

  defp name_bytes?(<<byte, rest::binary>>) when is_name_byte(byte), do: name_bytes?(rest)
  defp name_bytes?(rest), do: rest == <<>>

  # A value that is a marker is not valid. `join_session_cookie/2` reads such
  # a head cookie as a marker, not as a value.
  defp check_value(value) when is_binary(value) and value != "" do
    if value_bytes?(value) and marker(value) == :plain,
      do: :ok,
      else: {:error, :invalid_value}
  end

  defp check_value(_value), do: {:error, :invalid_value}

  defp value_bytes?(<<byte, rest::binary>>) when is_value_byte(byte), do: value_bytes?(rest)
  defp value_bytes?(rest), do: rest == <<>>

  defp check_size(size, _reason) when is_integer(size), do: :ok
  defp check_size(_size, reason), do: {:error, reason}

  # The names in `existing_names`. The keys of a map are the names, in the
  # sequence of `Enum.sort/1`. A struct is a map, but it is not a map of cookies. The
  # message does not show the content, because it can hold a sealed session.
  defp names_of!(%module{}) do
    raise ArgumentError, "#{@names_message}, got a #{inspect(module)} struct"
  end

  defp names_of!(names) when is_map(names), do: names |> Map.keys() |> Enum.sort()

  defp names_of!(names) when is_list(names) do
    if List.improper?(names), do: raise(ArgumentError, @names_message), else: names
  end

  defp names_of!(_names), do: raise(ArgumentError, @names_message)

  defp check_cookies!(%module{}) do
    raise ArgumentError, "#{@cookies_message}, got a #{inspect(module)} struct"
  end

  defp check_cookies!(cookies) when is_map(cookies), do: :ok
  defp check_cookies!(_cookies), do: raise(ArgumentError, @cookies_message)

  # -- Sizes ------------------------------------------------------------------

  # The largest size that a text can have on the wire. A cookie writer can
  # percent-encode each byte that is not a light byte. The result has 3 bytes.
  defp weight(text), do: weight(text, 0)

  defp weight(<<byte, rest::binary>>, sum) when is_light_byte(byte), do: weight(rest, sum + 1)
  defp weight(<<_byte, rest::binary>>, sum), do: weight(rest, sum + 3)
  defp weight(<<>>, sum), do: sum

  # The `1` is the `=` between the name and the value.
  defp cookie_size({cookie_name, cookie_value}),
    do: weight(cookie_name) + 1 + weight(cookie_value)

  # The `2` is the `; ` between two cookies in a `cookie` request header.
  defp check_total_size(cookies, max_total_size) do
    total = Enum.sum_by(cookies, &cookie_size/1) + 2 * (length(cookies) - 1)
    if total > max_total_size, do: {:error, :session_too_large}, else: :ok
  end

  # -- Split ------------------------------------------------------------------

  defp cookies_for(name, value, max_cookie_size) do
    if cookie_size({name, value}) <= max_cookie_size do
      {:ok, [{name, value}]}
    else
      with {:ok, chunks} <- chunks(name, value, max_cookie_size, 0, []) do
        add_head(chunks, name, value, max_cookie_size)
      end
    end
  end

  # The head cookie with the marker is the last cookie. It must fit also.
  defp add_head(chunks, name, value, max_cookie_size) do
    head = {name, @marker_prefix <> Integer.to_string(length(chunks)) <> "-" <> tag(value)}

    if cookie_size(head) <= max_cookie_size,
      do: {:ok, chunks ++ [head]},
      else: {:error, :max_cookie_size_too_small}
  end

  defp chunks(_name, <<>>, _max_cookie_size, _index, chunks), do: {:ok, Enum.reverse(chunks)}

  defp chunks(_name, _rest, _max_cookie_size, @max_chunks, _chunks),
    do: {:error, :too_many_chunks}

  defp chunks(name, rest, max_cookie_size, index, chunks) do
    chunk_name = chunk_name(name, index)

    case prefix_size(rest, max_cookie_size - weight(chunk_name) - 1, 0) do
      0 ->
        {:error, :max_cookie_size_too_small}

      size ->
        chunk = {chunk_name, binary_part(rest, 0, size)}
        rest = binary_part(rest, size, byte_size(rest) - size)
        chunks(name, rest, max_cookie_size, index + 1, [chunk | chunks])
    end
  end

  # The number of bytes in the longest prefix whose weight is not larger than
  # the capacity.
  defp prefix_size(<<byte, rest::binary>>, capacity, size) when is_light_byte(byte) do
    if capacity >= 1, do: prefix_size(rest, capacity - 1, size + 1), else: size
  end

  defp prefix_size(<<_byte, rest::binary>>, capacity, size) do
    if capacity >= 3, do: prefix_size(rest, capacity - 3, size + 1), else: size
  end

  defp prefix_size(<<>>, _capacity, size), do: size

  defp chunk_name(name, index), do: name <> @separator <> Integer.to_string(index)

  # The first 16 hexadecimal characters of the SHA-256 digest of the value.
  defp tag(value) do
    :sha256 |> :crypto.hash(value) |> Base.encode16(case: :lower) |> binary_part(0, @tag_size)
  end

  # -- Join -------------------------------------------------------------------

  # A cookie that is not there, an empty value and a value that is not a
  # binary are the same: the cookie is absent.
  defp cookie_value(cookies, cookie_name) do
    case cookies do
      %{^cookie_name => value} when is_binary(value) and value != "" -> value
      _ -> :absent
    end
  end

  # Reads `chunks-N-T`: `{N, T}` for a marker, `:plain` for each other text.
  # N has 1 to 3 digits and no zero at the start. T has 16 lowercase
  # hexadecimal characters. The functions use byte operations here, not a
  # `Regex`, because a cookie value can be a binary that is not valid UTF-8.
  defp marker(<<@marker_prefix, rest::binary>>) do
    case rest do
      <<d1, ?-, tag::binary-size(@tag_size)>> -> marker([d1], tag)
      <<d1, d2, ?-, tag::binary-size(@tag_size)>> -> marker([d1, d2], tag)
      <<d1, d2, d3, ?-, tag::binary-size(@tag_size)>> -> marker([d1, d2, d3], tag)
      _ -> :plain
    end
  end

  defp marker(_value), do: :plain

  defp marker([first | _rest] = digits, tag) do
    if first != ?0 and Enum.all?(digits, &(&1 in ?0..?9)) and lower_hex?(tag),
      do: {List.to_integer(digits), tag},
      else: :plain
  end

  defp lower_hex?(<<byte, rest::binary>>) when byte in ?0..?9 or byte in ?a..?f,
    do: lower_hex?(rest)

  defp lower_hex?(rest), do: rest == <<>>

  # A head cookie that is not a marker holds the sealed value.
  defp join_head(_name, _cookies, head, :plain), do: head

  # Reads exactly the chunks that the marker names. The result is `nil` if a
  # chunk is absent. The result is also `nil` if the chunks together are not
  # valid UTF-8, or if their tag is not the tag in the marker. The comparison
  # of the tags takes the same time for each pair of tags.
  defp join_head(name, cookies, _head, {count, tag}) do
    with {:ok, values} <- chunk_values(name, cookies, count, 0, []),
         value = IO.iodata_to_binary(values),
         true <- String.valid?(value),
         true <- :crypto.hash_equals(tag(value), tag) do
      value
    else
      _ -> nil
    end
  end

  defp chunk_values(_name, _cookies, count, count, values), do: {:ok, Enum.reverse(values)}

  defp chunk_values(name, cookies, count, index, values) do
    case cookie_value(cookies, chunk_name(name, index)) do
      :absent -> :absent
      value -> chunk_values(name, cookies, count, index + 1, [value | values])
    end
  end

  # -- Names ------------------------------------------------------------------

  # The session cookie names in `elements` that are not keys of `skip`, in the
  # sequence of the first occurrence. Each name occurs one time.
  defp session_names(name, elements, skip) do
    {names, _seen} =
      Enum.reduce(elements, {[], skip}, fn element, {names, seen} ->
        if session_cookie_name?(name, element) and not is_map_key(seen, element),
          do: {[element | names], Map.put(seen, element, true)},
          else: {names, seen}
      end)

    Enum.reverse(names)
  end

  # A session cookie name is `name`, or `name`, `_` and one or more ASCII
  # digits. An element that is not a binary is not a name.
  defp session_cookie_name?(name, name), do: true

  defp session_cookie_name?(name, candidate) when is_binary(candidate) do
    prefix = name <> @separator
    prefix_size = byte_size(prefix)

    byte_size(candidate) > prefix_size and binary_part(candidate, 0, prefix_size) == prefix and
      digits?(binary_part(candidate, prefix_size, byte_size(candidate) - prefix_size))
  end

  defp session_cookie_name?(_name, _candidate), do: false

  defp digits?(<<byte, rest::binary>>) when byte in ?0..?9, do: digits?(rest)
  defp digits?(rest), do: rest == <<>>
end
