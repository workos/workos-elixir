# @oagen-ignore-file — hand-maintained tests for the session cookie helpers.

defmodule WorkOS.Session.CookieTest do
  use ExUnit.Case, async: true

  import Plug.Test, only: [conn: 2]

  alias Plug.Conn
  alias WorkOS.Session
  alias WorkOS.Session.Cookie

  @default_max_cookie_size 3936
  @no_total_limit 1_000_000

  # The bytes that a cookie name and a sealed value can have.
  @name_bytes List.to_tuple(
                ~c"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#&'*+-.^_`|~"
              )
  @value_bytes [[0x21], 0x23..0x2B, 0x2D..0x3A, 0x3C..0x5B, 0x5D..0x7E]
               |> Enum.concat()
               |> List.to_tuple()
  @base64_bytes List.to_tuple(
                  ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
                )
  @light_bytes List.to_tuple(
                 ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_."
               )
  @heavy_bytes List.to_tuple(~c"!#$%&'()*+/:<=>?@[]^`{|}~")

  @not_utf8 <<0xFF, 0xFE>>

  @cookie_name "wos-session"
  @cookie_opts [path: "/", http_only: true, secure: true, same_site: "Lax", max_age: 1_209_600]
  @cookie_password Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  # -- Table of cases ---------------------------------------------------------
  #
  # Each row of the fixture is one call, or one sequence of calls, with its
  # result. A text is a JSON string, or `{"repeat", "bytes", "offset"}`: a text
  # of `bytes` characters, where character `i` is
  # `repeat[(offset + i) mod length(repeat)]`.

  describe "table of cases" do
    for %{"id" => id} = table_case <- WorkOS.TestFixtures.fixture("session_cookie/cases") do
      test "#{id}" do
        run_case(unquote(Macro.escape(table_case)))
      end
    end
  end

  defp run_case(%{"fn" => "split", "in" => input, "error" => "invalid_argument"} = table_case) do
    if table_case["elixir_raises"] do
      assert_raise ArgumentError, fn -> split(input) end
    else
      assert {:error, reason} = split(input)
      assert is_atom(reason)
    end
  end

  defp run_case(%{"fn" => "split", "in" => input, "expect" => expect}) do
    assert split(input) ==
             {:ok, %{cookies: pairs(expect["cookies"]), stale_names: expect["stale_names"]}}
  end

  defp run_case(%{"fn" => "join", "in" => input, "error" => "invalid_argument"}) do
    assert_raise ArgumentError, fn ->
      Cookie.join_session_cookie(input["name"], cookies(input))
    end
  end

  defp run_case(%{"fn" => "join", "in" => input, "expect" => expect}) do
    assert Cookie.join_session_cookie(input["name"], cookies(input)) == text(expect)
  end

  defp run_case(%{"fn" => "names", "in" => input, "error" => "invalid_argument"}) do
    assert_raise ArgumentError, fn ->
      Cookie.session_cookie_names(input["name"], container(input, "existing_names"))
    end
  end

  defp run_case(%{"fn" => "names", "in" => input, "expect" => expect}) do
    assert Cookie.session_cookie_names(input["name"], container(input, "existing_names")) ==
             expect
  end

  # The sequence: read the start jar, split, write with and without the
  # deletion of the stale names, read again, and log out.
  defp run_case(%{"fn" => "scenario", "scenario" => scenario, "expect" => expect}) do
    name = scenario["name"]
    start_pairs = pairs(scenario["jar"])
    start_jar = Map.new(start_pairs)
    new_value = text(expect["join"])

    assert Cookie.join_session_cookie(name, start_jar) == text(expect["join_before"])

    existing_names = Enum.map(start_pairs, &elem(&1, 0))
    input = scenario |> Map.put("existing_names", existing_names) |> Map.delete("jar")
    assert {:ok, %{cookies: cookies, stale_names: stale_names}} = split(input)
    assert cookies == pairs(expect["cookies"])
    assert stale_names == expect["stale_names"]

    without_delete = Map.merge(start_jar, Map.new(cookies))
    assert without_delete == jar(expect["jar_without_delete"])
    assert Cookie.join_session_cookie(name, without_delete) == new_value

    with_delete = start_jar |> Map.drop(stale_names) |> Map.merge(Map.new(cookies))
    assert with_delete == jar(expect["jar_with_delete"])
    assert Cookie.join_session_cookie(name, with_delete) == new_value

    assert Enum.sort(Cookie.session_cookie_names(name, with_delete)) ==
             cookies |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    for jar <- [without_delete, with_delete] do
      after_logout = Map.drop(jar, Cookie.session_cookie_names(name, Map.keys(jar)))
      assert after_logout == jar(expect["jar_after_logout"])
      assert Cookie.join_session_cookie(name, after_logout) == nil
    end
  end

  # A row with no `max_cookie_size` member shows the default of the argument.
  defp split(%{"max_cookie_size" => max_cookie_size} = input) do
    Cookie.split_session_cookie(
      input["name"],
      text(input["value"]),
      container(input, "existing_names"),
      input["max_total_size"],
      max_cookie_size
    )
  end

  defp split(input) do
    Cookie.split_session_cookie(
      input["name"],
      text(input["value"]),
      container(input, "existing_names"),
      input["max_total_size"]
    )
  end

  defp cookies(input) do
    case container(input, "cookies") do
      cookies when is_map(cookies) and not is_struct(cookies) -> jar(cookies)
      other -> other
    end
  end

  # `"container": "elixir_struct"` gives a struct in place of the map.
  defp container(%{"container" => "elixir_struct"}, _key), do: %Conn.Unfetched{aspect: :cookies}
  defp container(input, key), do: input[key]

  defp jar(object), do: Map.new(object, fn {name, value} -> {name, text(value)} end)
  defp pairs(list), do: Enum.map(list, fn [name, value] -> {name, text(value)} end)

  defp text(%{"repeat" => repeat, "bytes" => bytes} = spec) do
    offset = Map.get(spec, "offset", 0)
    size = byte_size(repeat)

    for index <- 0..(bytes - 1)//1, into: <<>> do
      <<:binary.at(repeat, rem(offset + index, size))>>
    end
  end

  defp text(other), do: other

  # -- Properties ---------------------------------------------------------------
  #
  # The inputs come from a generator with a fixed seed. Thus each run uses the
  # same inputs.

  describe "properties" do
    test "a write on top of the cookies of an earlier session gives the new value" do
      :rand.seed(:exsss, {2026, 12, 4})

      forms =
        for _ <- 1..400 do
          name = random_name()
          value = random_value(1 + :rand.uniform(1500))
          max_cookie_size = weight(name) + 28 + :rand.uniform(150)
          start_jar = random_jar(name)
          existing_names = if :rand.uniform(2) == 1, do: start_jar, else: Map.keys(start_jar)

          assert {:ok, result} =
                   Cookie.split_session_cookie(
                     name,
                     value,
                     existing_names,
                     @no_total_limit,
                     max_cookie_size
                   )

          check_result({name, value, max_cookie_size}, start_jar, existing_names, result)
        end

      # The generator gives the two forms of a result.
      assert Enum.count(forms, &(&1 == :one_cookie)) >= 10
      assert Enum.count(forms, &(&1 == :chunks)) >= 300
    end

    test "the total size is at most max_total_size, and one byte less gives the error" do
      :rand.seed(:exsss, {7, 11, 13})

      for _ <- 1..150 do
        name = random_name()
        value = random_value(1 + :rand.uniform(1200))
        max_cookie_size = weight(name) + 28 + :rand.uniform(150)

        assert {:ok, %{cookies: cookies} = result} = split_all(name, value, max_cookie_size)
        total = total_size(cookies)

        assert Cookie.split_session_cookie(name, value, [], total, max_cookie_size) ==
                 {:ok, result}

        assert Cookie.split_session_cookie(name, value, [], total - 1, max_cookie_size) ==
                 {:error, :session_too_large}
      end
    end

    test "a value that fits in the default size gives one cookie with the full value" do
      :rand.seed(:exsss, {3, 5, 8})

      for _ <- 1..100 do
        name = random_name()
        value = random_value(:rand.uniform(1299))
        size = size({name, value})

        assert size <= @default_max_cookie_size

        assert Cookie.split_session_cookie(name, value, [], size) ==
                 {:ok, %{cookies: [{name, value}], stale_names: []}}

        assert Cookie.join_session_cookie(name, %{name => value}) == value
      end
    end

    test "the default of max_cookie_size is 3936" do
      fits = String.duplicate("a", @default_max_cookie_size - byte_size(@cookie_name) - 1)

      assert Cookie.split_session_cookie(@cookie_name, fits, [], @no_total_limit) ==
               {:ok, %{cookies: [{@cookie_name, fits}], stale_names: []}}

      assert {:ok, %{cookies: cookies} = result} =
               Cookie.split_session_cookie(@cookie_name, fits <> "a", [], @no_total_limit)

      assert Cookie.split_session_cookie(@cookie_name, fits <> "a", [], @no_total_limit, 3936) ==
               {:ok, result}

      assert [{"wos-session_0", first}, {"wos-session_1", "aaa"}, {@cookie_name, marker}] =
               cookies

      assert size({"wos-session_0", first}) == @default_max_cookie_size
      assert first <> "aaa" == fits <> "a"
      assert marker == "chunks-2-" <> tag(fits <> "a")
    end

    test "hostile cookies give no error and no long run time" do
      tag = tag("x")
      long = String.duplicate("a", 1_000_000)
      orphans = Map.new(0..9_999, &{"s_#{&1}", "x"})

      inputs = [
        # A marker with no chunk cookie, and a marker with 1 of 999 chunk cookies.
        {"s", %{"s" => "chunks-3-#{tag}"}},
        {"s", %{"s" => "chunks-999-#{tag}", "s_0" => "x"}},
        {"s", %{"s" => "chunks-999-#{tag}", "s_998" => "x"}},
        # 10,000 chunk cookies with no head cookie.
        {"s", orphans},
        # Very long names and values.
        {"s", %{"s" => "chunks-2-#{tag}", "s_0" => long, "s_1" => long}},
        {"s", %{long => long, "s_0" => long}},
        {String.duplicate("s", 100_000), %{"s" => long}},
        # Values and names that are not binaries.
        {"s", %{"s" => nil}},
        {"s", %{"s" => 7}},
        {"s", %{"s" => ["chunks-1-#{tag}"], "s_0" => "x"}},
        {"s", %{"s" => "chunks-2-#{tag}", "s_0" => "x", "s_1" => %{"a" => "b"}}},
        {"s", %{"s" => "chunks-2-#{tag}", "s_0" => :x, "s_1" => 1.5}},
        {"s", %{:s => "abc", 7 => "abc", nil => "abc"}}
      ]

      {microseconds, results} =
        :timer.tc(fn ->
          Enum.map(inputs, fn {name, cookies} -> Cookie.join_session_cookie(name, cookies) end)
        end)

      assert Enum.all?(results, &is_nil/1)
      assert microseconds < 5_000_000

      # A head cookie with a plain value of 1,000,000 bytes is the result.
      assert Cookie.join_session_cookie("s", Map.put(orphans, "s", long)) == long
      assert Cookie.session_cookie_names("s", orphans) == Enum.sort(Map.keys(orphans))
    end

    test "chunk cookies with no head cookie give nil" do
      :rand.seed(:exsss, {17, 19, 23})

      for _ <- 1..100 do
        {name, value, cookies, _max_cookie_size} = random_chunks()
        orphans = cookies |> Map.new() |> Map.delete(name)

        assert map_size(orphans) >= 2
        assert Cookie.join_session_cookie(name, orphans) == nil
        assert Cookie.join_session_cookie(name, Map.put(orphans, name, "")) == nil
        assert Cookie.join_session_cookie(name, Map.put(orphans, name, nil)) == nil
        assert Cookie.join_session_cookie(name, Map.new(cookies)) == value
      end
    end

    test "a head cookie with a plain value and old chunk cookies give the plain value" do
      :rand.seed(:exsss, {29, 31, 37})

      for _ <- 1..100 do
        {name, _value, cookies, _max_cookie_size} = random_chunks()
        plain = random_value(:rand.uniform(60))
        jar = cookies |> Map.new() |> Map.put(name, plain)

        assert Cookie.join_session_cookie(name, jar) == plain
      end
    end

    test "a name with the special characters of a regular expression is plain text" do
      existing_names = ["abc", "abc_0", "a.c", "a.c_0", ".*", ".*_0", "s", "ss_0", "a", "b_0"]

      assert Cookie.session_cookie_names(".*", existing_names) == [".*", ".*_0"]
      assert Cookie.session_cookie_names("a.c", existing_names) == ["a.c", "a.c_0"]
      assert Cookie.session_cookie_names("s*", existing_names) == []
      assert Cookie.session_cookie_names("s+", existing_names) == []
      assert Cookie.session_cookie_names("^s", existing_names) == []
      assert Cookie.session_cookie_names("a|b", existing_names) == []

      assert Cookie.session_cookie_names("a|b", ["a|b_12", "a", "b_0", "a|b"]) == [
               "a|b_12",
               "a|b"
             ]

      assert Cookie.join_session_cookie(".*", %{"abc" => "x", "s" => "y"}) == nil
      assert Cookie.join_session_cookie("a|b", %{"a" => "x", "b" => "y"}) == nil

      :rand.seed(:exsss, {41, 43, 47})

      for _ <- 1..150 do
        name = random_text(List.to_tuple(~c".*+^|ab"), :rand.uniform(6))
        value = random_value(40 + :rand.uniform(200))
        # A regular expression with the name as its pattern can match these names.
        decoys = ["", "a", "b", "ab", "aab", "ab_0", "a_0", "b_0", "x" <> name <> "_0", "_0"]
        decoys = Enum.reject(decoys, &session_cookie_name?(name, &1))

        assert {:ok, %{cookies: cookies, stale_names: stale_names}} =
                 Cookie.split_session_cookie(
                   name,
                   value,
                   decoys ++ [name <> "_998"],
                   @no_total_limit,
                   weight(name) + 40
                 )

        assert stale_names == [name <> "_998"]
        jar = Map.merge(Map.new(decoys, &{&1, "decoy"}), Map.new(cookies))
        assert Cookie.join_session_cookie(name, jar) == value

        assert Enum.sort(Cookie.session_cookie_names(name, jar)) ==
                 cookies |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      end
    end

    test "a marker with the chunk cookies of another value gives nil" do
      :rand.seed(:exsss, {53, 59, 61})

      for _ <- 1..150 do
        {name, value, cookies, max_cookie_size} = random_chunks()
        jar = Map.new(cookies)
        count = map_size(jar) - 1
        index = :rand.uniform(count) - 1
        chunk_name = "#{name}_#{index}"

        # The chunk cookies of an older session, and the chunks of two sessions.
        older = different_value(value)
        {:ok, %{cookies: older_cookies}} = split_all(name, older, max_cookie_size)
        older_jar = Map.new(older_cookies)
        mixed = Map.put(jar, chunk_name, older_jar[chunk_name])

        assert Cookie.join_session_cookie(name, Map.put(older_jar, name, jar[name])) == nil
        assert mixed == jar or Cookie.join_session_cookie(name, mixed) == nil

        # One chunk with one different character.
        changed = Map.update!(jar, chunk_name, &change_one_byte/1)
        assert Cookie.join_session_cookie(name, changed) == nil

        # The correct count with the tag of another value.
        wrong_tag = Map.put(jar, name, "chunks-#{count}-#{tag(older)}")
        assert Cookie.join_session_cookie(name, wrong_tag) == nil

        # One chunk less, and one chunk more.
        short = Map.put(jar, name, "chunks-#{count - 1}-#{tag(value)}")

        long =
          jar
          |> Map.put(name, "chunks-#{count + 1}-#{tag(value)}")
          |> Map.put("#{name}_#{count}", "a")

        assert Cookie.join_session_cookie(name, short) == nil
        assert Cookie.join_session_cookie(name, long) == nil

        assert Cookie.join_session_cookie(name, jar) == value
      end
    end
  end

  # -- Binaries that are not valid UTF-8 ----------------------------------------

  describe "binaries that are not valid UTF-8" do
    test "a plain head value that is not valid UTF-8 is the result" do
      assert Cookie.join_session_cookie("s", %{"s" => @not_utf8}) == @not_utf8

      assert Cookie.join_session_cookie("s", %{"s" => <<"chunks-1-", 0xFF>>}) ==
               <<"chunks-1-", 0xFF>>
    end

    test "chunks that are not valid UTF-8 give nil, also with the tag of their bytes" do
      for bytes <- [
            @not_utf8,
            # A surrogate, an overlong form, a code point above U+10FFFF and a cut sequence.
            <<0xED, 0xA0, 0x80>>,
            <<0xC0, 0x80>>,
            <<0xF4, 0x90, 0x80, 0x80>>,
            <<0xE2, 0x82>>
          ] do
        refute String.valid?(bytes)

        one_chunk = %{"s" => "chunks-1-#{tag(bytes)}", "s_0" => bytes}
        two_chunks = %{"s" => "chunks-2-#{tag("ab" <> bytes)}", "s_0" => "ab", "s_1" => bytes}
        other_tag = %{"s" => "chunks-1-0123456789abcdef", "s_0" => bytes}

        assert Cookie.join_session_cookie("s", one_chunk) == nil
        assert Cookie.join_session_cookie("s", two_chunks) == nil
        assert Cookie.join_session_cookie("s", other_tag) == nil
      end
    end

    test "a character whose bytes are in two chunks is in the result" do
      value = <<0xF0, 0x9F, 0x98, 0x80>>
      assert tag(value) == "f0443a342c5ef547"

      cookies = %{
        "s" => "chunks-2-f0443a342c5ef547",
        "s_0" => <<0xF0, 0x9F>>,
        "s_1" => <<0x98, 0x80>>
      }

      refute String.valid?(cookies["s_0"])
      refute String.valid?(cookies["s_1"])
      assert Cookie.join_session_cookie("s", cookies) == value
    end

    test "a cookie name that is not valid UTF-8 does not change the result" do
      others = %{
        @not_utf8 => "x",
        <<"s_", 0xFF>> => "x",
        <<"s", 0xFF>> => "x",
        <<0xFF, "s">> => "x"
      }

      assert Cookie.join_session_cookie("s", Map.put(others, "s", "abc")) == "abc"

      chunks = %{"s" => "chunks-2-#{tag("abcdef")}", "s_0" => "abc", "s_1" => "def"}
      assert Cookie.join_session_cookie("s", Map.merge(others, chunks)) == "abcdef"
      assert Cookie.session_cookie_names("s", Map.merge(others, chunks)) == ["s", "s_0", "s_1"]
    end

    test "an element of existing_names that is not valid UTF-8 is not a name of the session" do
      existing_names = [
        @not_utf8,
        "s",
        <<"s_", 0xFF>>,
        <<"s_1", 0xFF>>,
        <<0xFF, "s_1">>,
        "s_0",
        <<"s", 0xFF, "_0">>,
        <<"s_", 0xD9, 0xA1>>
      ]

      assert Cookie.session_cookie_names("s", existing_names) == ["s", "s_0"]
      assert Cookie.session_cookie_names("s", Map.from_keys(existing_names, "x")) == ["s", "s_0"]

      assert Cookie.split_session_cookie("s", "abc", existing_names, @no_total_limit) ==
               {:ok, %{cookies: [{"s", "abc"}], stale_names: ["s_0"]}}

      assert Cookie.split_session_cookie("s", "abc", Map.from_keys(existing_names, "x"), 100) ==
               {:ok, %{cookies: [{"s", "abc"}], stale_names: ["s_0"]}}
    end

    test "a name and a value that are not valid UTF-8 are not valid arguments" do
      assert Cookie.split_session_cookie(@not_utf8, "abc", [], 100) == {:error, :invalid_name}
      assert Cookie.split_session_cookie("s", @not_utf8, [], 100) == {:error, :invalid_value}
      assert_raise ArgumentError, fn -> Cookie.join_session_cookie(@not_utf8, %{}) end
      assert_raise ArgumentError, fn -> Cookie.session_cookie_names(@not_utf8, []) end
    end
  end

  # -- Containers ---------------------------------------------------------------

  describe "containers" do
    test "an existing_names that is not a list or a map raises ArgumentError" do
      for existing_names <- [
            nil,
            "s",
            "s_0",
            7,
            1.5,
            :s,
            {"s", "abc"},
            %Conn.Unfetched{aspect: :cookies},
            MapSet.new(["s"]),
            1..3,
            ["s" | "s_0"]
          ] do
        assert_raise ArgumentError, fn -> Cookie.session_cookie_names("s", existing_names) end

        assert_raise ArgumentError, fn ->
          Cookie.split_session_cookie("s", "abc", existing_names, @no_total_limit)
        end
      end
    end

    test "a cookies that is not a map raises ArgumentError" do
      for cookies <- [
            nil,
            "s=abc",
            7,
            1.5,
            :s,
            [],
            [{"s", "abc"}],
            ["s"],
            {"s", "abc"},
            %Conn.Unfetched{aspect: :cookies},
            MapSet.new(["s"])
          ] do
        assert_raise ArgumentError, fn -> Cookie.join_session_cookie("s", cookies) end
      end
    end

    # The last four calls have the arguments in the wrong sequence. Then the
    # name is the map of cookies, or it is the sealed session.
    test "the message of the error does not show the cookies" do
      secret = "SEALED/SESSION+VALUE=="
      request_cookies = %{"s" => secret, "csrf" => secret}

      for call <- [
            fn -> Cookie.join_session_cookie("s", [{"s", secret}]) end,
            fn -> Cookie.join_session_cookie("s", secret) end,
            fn -> Cookie.session_cookie_names("s", secret) end,
            fn -> Cookie.split_session_cookie("s", "abc", secret, 100) end,
            fn -> Cookie.join_session_cookie(request_cookies, "s") end,
            fn -> Cookie.session_cookie_names(request_cookies, "s") end,
            fn -> Cookie.join_session_cookie(secret, %{}) end,
            fn -> Cookie.session_cookie_names(secret, []) end
          ] do
        error = assert_raise ArgumentError, call
        refute shows?(Exception.message(error), secret)
      end
    end

    test "the functions ignore a nil element and a nil value" do
      existing_names = [nil, "s", nil, "s_0", nil]

      assert Cookie.session_cookie_names("s", existing_names) == ["s", "s_0"]

      assert Cookie.split_session_cookie("s", "abc", existing_names, 100) ==
               {:ok, %{cookies: [{"s", "abc"}], stale_names: ["s_0"]}}

      assert Cookie.join_session_cookie("s", %{"s" => nil, "s_0" => "x"}) == nil

      marker = "chunks-2-#{tag("abcdef")}"

      assert Cookie.join_session_cookie("s", %{"s" => marker, "s_0" => "abc", "s_1" => nil}) ==
               nil

      assert Cookie.join_session_cookie("s", %{"s" => marker, "s_0" => "abc", "s_1" => "def"}) ==
               "abcdef"
    end

    test "the functions ignore an element that is not a binary" do
      existing_names = [:s, ~c"s", 7, 1.5, true, ["s_0"], %{"s" => "x"}, {"s", "x"}, "s_1"]

      assert Cookie.session_cookie_names("s", existing_names) == ["s_1"]
      assert Cookie.session_cookie_names("s", %{:s => "x", 7 => "x", "s_1" => "x"}) == ["s_1"]
    end

    # `Enum.filter/2` and `Map.to_list/1` make such a list from a map of cookies.
    test "a list of {name, value} pairs gives no names" do
      request_cookies = %{"s" => "chunks-1-#{tag("abc")}", "s_0" => "abc", "theme" => "dark"}

      assert Cookie.session_cookie_names("s", Map.to_list(request_cookies)) == []

      assert Cookie.session_cookie_names("s", Enum.filter(request_cookies, fn _ -> true end)) ==
               []

      assert Cookie.session_cookie_names("s", Map.keys(request_cookies)) == ["s", "s_0"]
      assert Cookie.session_cookie_names("s", request_cookies) == ["s", "s_0"]
    end

    test "a map with 40 session cookie names gives the names in the sequence of Enum.sort/1" do
      session_names = Enum.map(-1..38, &if(&1 < 0, do: "s", else: "s_#{&1}"))
      other_names = ["csrf", "s_x", "sid", "theme", "s_", "S_1"]
      request_cookies = Map.from_keys(session_names ++ other_names, "v")

      assert length(session_names) == 40
      # A map of more than 32 keys does not keep its keys in that sequence.
      refute Map.keys(request_cookies) == Enum.sort(Map.keys(request_cookies))

      assert Cookie.session_cookie_names("s", request_cookies) == Enum.sort(session_names)

      assert Cookie.split_session_cookie("s", "abc", request_cookies, 100) ==
               {:ok, %{cookies: [{"s", "abc"}], stale_names: Enum.sort(session_names) -- ["s"]}}
    end

    test "a name occurs one time in the result, in the sequence of the first occurrence" do
      existing_names = ["s_2", "s", "s_2", "s_10", "s", "s_1", "s_10"]

      assert Cookie.session_cookie_names("s", existing_names) == ["s_2", "s", "s_10", "s_1"]

      assert {:ok, %{stale_names: ["s_2", "s_10", "s_1"]}} =
               Cookie.split_session_cookie("s", "abc", existing_names, 100)
    end
  end

  # -- Arguments ----------------------------------------------------------------

  describe "arguments" do
    test "split gives a reason for each argument that is not valid" do
      for name <- ["", "a b", "a$", "a%", "a=b", "a;b", "é", nil, 7, :s, ~c"s"] do
        assert Cookie.split_session_cookie(name, "abc", [], 100) == {:error, :invalid_name}
      end

      for value <- [
            "",
            "a b",
            "a;b",
            "a,b",
            ~s(a"b),
            "a\\b",
            "é",
            "chunks-3-0123456789abcdef",
            nil,
            7
          ] do
        assert Cookie.split_session_cookie("s", value, [], 100) == {:error, :invalid_value}
      end

      for size <- [nil, 4.0, 100.5, "100", true, [100], :infinity] do
        assert Cookie.split_session_cookie("s", "abc", [], size) ==
                 {:error, :invalid_max_total_size}

        assert Cookie.split_session_cookie("s", "abc", [], 100, size) ==
                 {:error, :invalid_max_cookie_size}
      end
    end

    test "split gives a reason for a size that is too small" do
      letters = String.duplicate("a", 30_000)

      # No byte of the value fits in the first chunk cookie.
      assert Cookie.split_session_cookie("s", "abcdef", [], @no_total_limit, 4) ==
               {:error, :max_cookie_size_too_small}

      # The chunk cookies fit, but the head cookie with the marker does not fit.
      assert Cookie.split_session_cookie("s", "abcdefghijkl", [], @no_total_limit, 10) ==
               {:error, :max_cookie_size_too_small}

      assert Cookie.split_session_cookie("s", "abc", [], @no_total_limit, -1) ==
               {:error, :max_cookie_size_too_small}

      assert Cookie.split_session_cookie("s", letters, [], @no_total_limit, 30) ==
               {:error, :too_many_chunks}

      assert Cookie.split_session_cookie("s", "abc", [], 4) == {:error, :session_too_large}
      assert Cookie.split_session_cookie("s", "abc", [], -1) == {:error, :session_too_large}

      assert Cookie.split_session_cookie("s", "abc", [], 5) ==
               {:ok, %{cookies: [{"s", "abc"}], stale_names: []}}
    end

    test "join and names raise ArgumentError for a name that is not valid" do
      for name <- ["", "a b", "a$", "a%", "a=b", "é", nil, 7, :s] do
        assert_raise ArgumentError, fn -> Cookie.join_session_cookie(name, %{}) end
        assert_raise ArgumentError, fn -> Cookie.session_cookie_names(name, []) end
      end
    end

    test "a size above 2,147,483,647 gives the same result as 1,000,000" do
      value = String.duplicate("abcdefghij", 500)

      for arguments <- [["s", "abc", ["s_0"]], ["s", value, ["s_7", "s"]]],
          size <- [2_147_483_648, 1_000_000_000_000, 2 ** 64, 2 ** 200] do
        [name, value, existing_names] = arguments
        expected = Cookie.split_session_cookie(name, value, existing_names, @no_total_limit)

        assert {:ok, _result} = expected
        assert Cookie.split_session_cookie(name, value, existing_names, size) == expected

        assert Cookie.split_session_cookie(name, "abc", existing_names, size, size) ==
                 {:ok, %{cookies: [{"s", "abc"}], stale_names: existing_names -- ["s"]}}
      end
    end

    test "a name of more than 255 bytes is valid" do
      name = String.duplicate("session-", 40)
      value = String.duplicate("abcdefghij", 800)
      long_element = name <> "_" <> String.duplicate("7", 300)

      assert byte_size(name) == 320

      assert {:ok, %{cookies: cookies, stale_names: [^long_element]}} =
               Cookie.split_session_cookie(name, value, [long_element, name], @no_total_limit)

      assert length(cookies) == 4
      assert Cookie.join_session_cookie(name, Map.new(cookies)) == value

      assert Cookie.session_cookie_names(name, [long_element, name <> "x", name]) ==
               [long_element, name]
    end
  end

  # -- Plug -----------------------------------------------------------------------
  #
  # `put_session/3` and `delete_session/1` follow the write path and the logout
  # of the examples in the documentation of the functions. When split gives an
  # error, `put_session/3` writes no cookie, and the example deletes the
  # session.

  describe "with the cookie functions of Plug" do
    test "a sealed session in chunks goes through the response and the request" do
      sealed = sealed_session(6_500)
      assert byte_size(sealed) > 2 * @default_max_cookie_size

      response = :get |> conn("/") |> put_session(sealed, 12_000) |> Conn.send_resp(200, "")
      set_cookies = Conn.get_resp_header(response, "set-cookie")

      assert length(set_cookies) >= 4
      assert Enum.all?(set_cookies, &(byte_size(&1) <= 4096))
      assert Enum.all?(set_cookies, &(byte_size(name_and_value(&1)) <= @default_max_cookie_size))

      request = request_with(set_cookies)
      joined = Cookie.join_session_cookie(@cookie_name, request.req_cookies)

      assert joined == sealed
      assert {:ok, %{"access_token" => token}} = Session.unseal_data(joined, @cookie_password)
      assert byte_size(token) == 6_500
    end

    test "a smaller session deletes the chunk cookies of the earlier session" do
      first =
        :get |> conn("/") |> put_session(sealed_session(6_500), 12_000) |> Conn.send_resp(200, "")

      request = first |> Conn.get_resp_header("set-cookie") |> request_with()
      chunk_names = Map.keys(request.req_cookies) -- [@cookie_name]
      small = sealed_session(100)

      response = request |> put_session(small, 12_000) |> Conn.send_resp(200, "")

      assert length(chunk_names) >= 3
      assert response.resp_cookies[@cookie_name].value == small

      for chunk_name <- chunk_names do
        assert %{max_age: 0, path: "/"} = response.resp_cookies[chunk_name]
        refute Map.has_key?(response.resp_cookies[chunk_name], :value)
      end
    end

    test "a session that is larger than max_total_size writes no session cookie" do
      response =
        :get |> conn("/") |> put_session(sealed_session(6_500), 6_000) |> Conn.send_resp(200, "")

      assert Conn.get_resp_header(response, "set-cookie") == []
    end

    test "a logout deletes each cookie of the session" do
      first =
        :get |> conn("/") |> put_session(sealed_session(6_500), 12_000) |> Conn.send_resp(200, "")

      request = first |> Conn.get_resp_header("set-cookie") |> request_with()

      response = request |> delete_session() |> Conn.send_resp(200, "")

      deleted =
        response
        |> Conn.get_resp_header("set-cookie")
        |> Enum.map(&name_and_value/1)
        |> Enum.sort()

      assert deleted == request.req_cookies |> Map.keys() |> Enum.sort() |> Enum.map(&(&1 <> "="))
      assert Enum.all?(Map.values(response.resp_cookies), &match?(%{max_age: 0}, &1))
    end

    test "the request cookies before fetch_cookies raise ArgumentError" do
      request = :get |> conn("/") |> Conn.put_req_header("cookie", "wos-session=abc")

      assert %Conn.Unfetched{aspect: :cookies} = request.req_cookies

      assert_raise ArgumentError, ~r/Plug.Conn.Unfetched/, fn ->
        Cookie.join_session_cookie(@cookie_name, request.req_cookies)
      end

      assert_raise ArgumentError, ~r/Plug.Conn.Unfetched/, fn ->
        Cookie.session_cookie_names(@cookie_name, request.req_cookies)
      end

      assert_raise ArgumentError, ~r/Plug.Conn.Unfetched/, fn ->
        Cookie.split_session_cookie(@cookie_name, "abc", request.req_cookies, @no_total_limit)
      end

      request = Conn.fetch_cookies(request)
      assert Cookie.join_session_cookie(@cookie_name, request.req_cookies) == "abc"
    end

    # `Map.get/2` has the map as its first argument. A call in that sequence
    # gives the request cookies as the name.
    test "an error for the arguments in the wrong sequence does not show the request cookies" do
      sealed = sealed_session(6_500)
      response = :get |> conn("/") |> put_session(sealed, 12_000) |> Conn.send_resp(200, "")
      set_cookies = Conn.get_resp_header(response, "set-cookie")
      request = request_with(["csrf=CSRF-TOKEN-VALUE; path=/" | set_cookies])
      values = [sealed | Map.values(request.req_cookies)]

      assert map_size(request.req_cookies) >= 5
      assert Cookie.join_session_cookie(@cookie_name, request.req_cookies) == sealed

      for call <- [
            fn -> Cookie.join_session_cookie(request.req_cookies, @cookie_name) end,
            fn -> Cookie.session_cookie_names(request.req_cookies, @cookie_name) end,
            fn -> Cookie.join_session_cookie(sealed, request.req_cookies) end,
            fn -> Cookie.session_cookie_names(sealed, request.req_cookies) end
          ] do
        error = assert_raise ArgumentError, call
        refute Enum.any?(values, &shows?(Exception.message(error), &1))
      end

      # split gives a reason for the same mistake, and a reason shows no cookie.
      assert Cookie.split_session_cookie(request.req_cookies, sealed, [], @no_total_limit) ==
               {:error, :invalid_name}
    end

    # The call of split has `name` and `value` in the wrong sequence. The calls
    # of join and names have a sealed session as `name`.
    test "an error for a sealed session as the name does not show the sealed session" do
      for secret <- ["SEALED/SESSION+VALUE==", sealed_session(6_500)] do
        result = Cookie.split_session_cookie(secret, @cookie_name, [], @no_total_limit)

        assert result == {:error, :invalid_name}
        refute shows?(inspect(result), secret)

        for call <- [
              fn -> Cookie.join_session_cookie(secret, %{@cookie_name => secret}) end,
              fn -> Cookie.session_cookie_names(secret, [@cookie_name, secret]) end
            ] do
          refute shows?(error_text(call), secret)
        end
      end
    end

    test "Plug sends a cookie of 4096 bytes and raises for one more byte" do
      name = "wos-session_0"
      value = String.duplicate("a", @default_max_cookie_size - byte_size(name) - 1)
      # `; path=`, a path of 143 bytes and `; HttpOnly`: 160 bytes of attributes.
      path = "/" <> String.duplicate("p", 142)

      response =
        :get
        |> conn("/")
        |> Conn.put_resp_cookie(name, value, path: path)
        |> Conn.send_resp(200, "")

      assert [set_cookie] = Conn.get_resp_header(response, "set-cookie")
      assert byte_size(set_cookie) == 4096

      assert_raise Conn.CookieOverflowError, fn ->
        :get
        |> conn("/")
        |> Conn.put_resp_cookie(name, value, path: path <> "p")
        |> Conn.send_resp(200, "")
      end
    end

    test "a marker is not a sealed session" do
      marker = "chunks-3-0123456789abcdef"

      assert {:error, _reason} = Session.unseal_data(marker, @cookie_password)

      assert %{authenticated: false, reason: "invalid_session_cookie"} =
               nil |> Session.new(marker, @cookie_password) |> Session.authenticate()
    end

    test "no session cookie gives the reason no_session_cookie_provided" do
      request =
        :get |> conn("/") |> Conn.put_req_header("cookie", "theme=dark") |> Conn.fetch_cookies()

      sealed = Cookie.join_session_cookie(@cookie_name, request.req_cookies)

      assert sealed == nil

      assert %{authenticated: false, reason: "no_session_cookie_provided"} =
               nil |> Session.new(sealed, @cookie_password) |> Session.authenticate()
    end
  end

  # The write path: delete the stale names and write the cookies in one response.
  defp put_session(conn, sealed_session, max_total_size) do
    conn = Conn.fetch_cookies(conn)

    case Cookie.split_session_cookie(
           @cookie_name,
           sealed_session,
           conn.req_cookies,
           max_total_size
         ) do
      {:ok, %{cookies: cookies, stale_names: stale_names}} ->
        conn = Enum.reduce(stale_names, conn, &Conn.delete_resp_cookie(&2, &1, @cookie_opts))

        Enum.reduce(cookies, conn, fn {name, value}, conn ->
          Conn.put_resp_cookie(conn, name, value, @cookie_opts)
        end)

      {:error, _reason} ->
        conn
    end
  end

  # The logout: delete each cookie of the session.
  defp delete_session(conn) do
    conn = Conn.fetch_cookies(conn)

    @cookie_name
    |> Cookie.session_cookie_names(conn.req_cookies)
    |> Enum.reduce(conn, &Conn.delete_resp_cookie(&2, &1, @cookie_opts))
  end

  defp sealed_session(access_token_size) do
    data = %{access_token: String.duplicate("t", access_token_size), refresh_token: "refresh"}
    {:ok, sealed} = Session.seal_session(data, @cookie_password)
    sealed
  end

  # The request that a browser sends after it stores the cookies of a response.
  defp request_with(set_cookies) do
    cookie = Enum.map_join(set_cookies, "; ", &name_and_value/1)
    :get |> conn("/") |> Conn.put_req_header("cookie", cookie) |> Conn.fetch_cookies()
  end

  defp name_and_value(set_cookie), do: set_cookie |> String.split(";", parts: 2) |> hd()

  # Gives `true` if the text holds the value, or a part of 8 bytes of the value.
  defp shows?(text, value) do
    size = min(byte_size(value), 8)

    Enum.any?(0..(byte_size(value) - size), fn start ->
      String.contains?(text, binary_part(value, start, size))
    end)
  end

  # Gives the full text of the `ArgumentError` of a call: the message, the text
  # form of the exception and the stack trace.
  defp error_text(call) do
    call.()
    flunk("the call gave no error")
  rescue
    error in ArgumentError ->
      Enum.join(
        [
          Exception.message(error),
          inspect(error),
          Exception.format(:error, error, __STACKTRACE__)
        ],
        "\n"
      )
  end

  # -- Helpers --------------------------------------------------------------------

  # Examines one result of split against the request cookies before the write.
  # Gives the form of the result.
  defp check_result({name, value, max_cookie_size}, start_jar, existing_names, result) do
    %{cookies: cookies, stale_names: stale_names} = result
    written = Map.new(cookies)

    # Each cookie fits.
    assert Enum.all?(cookies, &(size(&1) <= max_cookie_size))

    # A round trip gives the value.
    assert Cookie.join_session_cookie(name, written) == value

    # The stale names are the other session cookie names of the request.
    listed =
      if is_map(existing_names), do: Enum.sort(Map.keys(existing_names)), else: existing_names

    assert stale_names ==
             Enum.filter(
               listed,
               &(session_cookie_name?(name, &1) and not is_map_key(written, &1))
             )

    # With no deletion, the cookies of the earlier session stay. The result of
    # join is the new value.
    without_delete = Map.merge(start_jar, written)
    assert Cookie.join_session_cookie(name, without_delete) == value

    # After the deletion, the jar has the session cookies of the result only.
    # Each other cookie is the same as before.
    with_delete = start_jar |> Map.drop(stale_names) |> Map.merge(written)
    assert Cookie.join_session_cookie(name, with_delete) == value

    {session, others} =
      Map.split_with(with_delete, fn {key, _} -> session_cookie_name?(name, key) end)

    assert session == written
    assert others == Map.reject(start_jar, fn {key, _} -> session_cookie_name?(name, key) end)

    # A logout deletes each cookie of the session, and no other cookie.
    for jar <- [without_delete, with_delete] do
      after_logout = Map.drop(jar, Cookie.session_cookie_names(name, jar))
      assert after_logout == others
      assert Cookie.join_session_cookie(name, after_logout) == nil
    end

    if size({name, value}) <= max_cookie_size do
      assert cookies == [{name, value}]
      :one_cookie
    else
      count = length(cookies) - 1
      assert List.last(cookies) == {name, "chunks-#{count}-#{tag(value)}"}

      assert Enum.map(cookies, &elem(&1, 0)) ==
               Enum.map(0..(count - 1), &"#{name}_#{&1}") ++ [name]

      assert cookies |> Enum.take(count) |> Enum.map_join(&elem(&1, 1)) == value
      :chunks
    end
  end

  # A name, a value, the cookies of that value in 2 or more chunks, and the size.
  defp random_chunks do
    name = random_name()
    value = random_value(80 + :rand.uniform(400))
    max_cookie_size = weight(name) + 30 + :rand.uniform(40)
    {:ok, %{cookies: cookies}} = split_all(name, value, max_cookie_size)
    {name, value, cookies, max_cookie_size}
  end

  defp split_all(name, value, max_cookie_size),
    do: Cookie.split_session_cookie(name, value, [], @no_total_limit, max_cookie_size)

  defp random_name, do: random_text(@name_bytes, :rand.uniform(12))

  # A sealed value is base64 text. The other forms have more light bytes or
  # more heavy bytes.
  defp random_value(size) do
    case :rand.uniform(4) do
      1 -> random_text(@value_bytes, size)
      2 -> random_text(@light_bytes, size)
      3 -> random_text(@heavy_bytes, size)
      4 -> random_text(@base64_bytes, size)
    end
  end

  defp random_text(bytes, size) do
    for _ <- 1..size//1, into: <<>> do
      <<elem(bytes, :rand.uniform(tuple_size(bytes)) - 1)>>
    end
  end

  # A value of the same size with other bytes.
  defp different_value(value) do
    other = random_value(byte_size(value))
    if other == value, do: change_one_byte(value), else: other
  end

  defp change_one_byte(text) do
    position = :rand.uniform(byte_size(text)) - 1
    other = if :binary.at(text, position) == ?a, do: ?b, else: ?a

    binary_part(text, 0, position) <>
      <<other>> <> binary_part(text, position + 1, byte_size(text) - position - 1)
  end

  # The request cookies before a write: the cookies of an earlier session of
  # another size, with changes, and cookies with other names.
  defp random_jar(name) do
    earlier = random_value(:rand.uniform(1500))
    {:ok, %{cookies: cookies}} = split_all(name, earlier, weight(name) + 28 + :rand.uniform(150))
    count = length(cookies) - 1

    changes = [
      # A head cookie with the marker of another session.
      {name, "chunks-#{:rand.uniform(999)}-#{tag(random_value(8))}"},
      # Too many chunk cookies, and names with zeros at the start.
      {"#{name}_#{count}", "older"},
      {"#{name}_#{count + :rand.uniform(50)}", "older"},
      {"#{name}_00", "zeros"},
      {"#{name}_007", "zeros"},
      {"#{name}_#{:rand.uniform(1_000_000_000_000)}", "large"},
      # Names that are not names of the session.
      {"#{name}_", "other"},
      {"#{name}_x", "other"},
      {"#{name}_1_2", "other"},
      {"#{name}.0", "other"},
      {"#{name}X", "other"},
      {"X#{name}", "other"},
      {"csrf", "other"}
    ]

    jar =
      changes
      |> Enum.filter(fn _change -> :rand.uniform(3) == 1 end)
      |> Enum.reduce(Map.new(cookies), fn {key, value}, jar -> Map.put(jar, key, value) end)

    # Too few chunk cookies, a jar with no head cookie, and an empty jar.
    case :rand.uniform(8) do
      1 -> Map.delete(jar, "#{name}_#{:rand.uniform(max(count, 1)) - 1}")
      2 -> Map.delete(jar, name)
      3 -> %{}
      _ -> jar
    end
  end

  # The size rules again, for the tests: a byte that is not an ASCII letter, a
  # digit, `-`, `_` or `.` counts as 3.
  defp weight(text) do
    for <<byte <- text>>, reduce: 0 do
      sum -> if light?(byte), do: sum + 1, else: sum + 3
    end
  end

  defp light?(byte),
    do: byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte in ~c"-_."

  defp size({name, value}), do: weight(name) + 1 + weight(value)
  defp total_size(cookies), do: Enum.sum_by(cookies, &size/1) + 2 * (length(cookies) - 1)

  defp tag(value) do
    :sha256 |> :crypto.hash(value) |> Base.encode16(case: :lower) |> binary_part(0, 16)
  end

  # `name`, or `name`, `_` and one or more ASCII digits.
  defp session_cookie_name?(name, candidate) do
    prefix = name <> "_"

    candidate == name or
      (String.starts_with?(candidate, prefix) and
         String.replace_prefix(candidate, prefix, "") =~ ~r/\A[0-9]+\z/)
  end
end
