# @oagen-ignore-file — hand-maintained tests for sealed session helpers.

defmodule WorkOS.SessionTest do
  use ExUnit.Case, async: true

  @cookie_password Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
  @signing_key JOSE.JWK.generate_key({:rsa, 2048})
  @other_key JOSE.JWK.generate_key({:rsa, 2048})
  @kid "key_123"
  @ec_key JOSE.JWK.generate_key({:ec, "P-256"})
  @other_ec_key JOSE.JWK.generate_key({:ec, "P-256"})
  @p384_key JOSE.JWK.generate_key({:ec, "P-384"})
  @okp_key JOSE.JWK.generate_key({:okp, :Ed25519})
  @ec_kid "key_ec_123"

  setup do
    stub_api(fn conn -> flunk("unexpected request to #{conn.request_path}") end)
    :ok
  end

  # Each client gets its own client_id so the per-URL JWKS cache is not shared
  # between async tests.
  defp build_client do
    WorkOS.Client.new(
      api_key: "sk_test_key",
      client_id: "client_#{System.unique_integer([:positive])}",
      req_options: [plug: {Req.Test, WorkOS.Client}]
    )
  end

  defp stub_api(handler) do
    test_pid = self()

    Req.Test.stub(WorkOS.Client, fn conn ->
      if String.starts_with?(conn.request_path, "/sso/jwks/") do
        send(test_pid, :jwks_fetched)
        Req.Test.json(conn, %{"keys" => [public_jwk(@signing_key)]})
      else
        handler.(conn)
      end
    end)
  end

  defp public_jwk(key) do
    {_kty, jwk} = key |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()
    Map.merge(jwk, %{"kid" => @kid, "alg" => "RS256", "use" => "sig"})
  end

  defp jwt(claims, opts \\ []) do
    key = Keyword.get(opts, :key, @signing_key)
    header = %{"alg" => "RS256", "kid" => Keyword.get(opts, :kid, @kid)}
    {_jws, token} = key |> JOSE.JWT.sign(header, claims) |> JOSE.JWS.compact()
    token
  end

  defp authenticate(sealed) do
    build_client()
    |> WorkOS.Session.new(sealed, @cookie_password)
    |> WorkOS.Session.authenticate()
  end

  defp claims(overrides \\ %{}) do
    Map.merge(
      %{
        "sub" => "user_123",
        "sid" => "session_123",
        "auth_time" => System.system_time(:second),
        "org_id" => "org_123",
        "role" => "admin",
        "permissions" => ["posts:read"],
        "entitlements" => ["audit-logs"],
        "exp" => System.system_time(:second) + 3600
      },
      overrides
    )
  end

  defp sealed_session(claim_overrides \\ %{}, jwt_opts \\ []) do
    {:ok, sealed} =
      WorkOS.Session.seal_session(
        %{
          access_token: jwt(claims(claim_overrides), jwt_opts),
          refresh_token: "refresh_token_123",
          user: %WorkOS.User{id: "user_123", email: "user@example.com"},
          impersonator: nil
        },
        @cookie_password
      )

    sealed
  end

  # Helpers for the JWKS tests. The stubbed endpoint serves a list of keys, or
  # `{:document, term}` for a body that is not a JWKS. Each fetch reports to
  # the test.
  defp stub_jwks(keys) when is_list(keys), do: stub_jwks({:document, %{"keys" => keys}})

  defp stub_jwks({:document, document}) do
    test_pid = self()

    Req.Test.stub(WorkOS.Client, fn conn ->
      send(test_pid, :jwks_fetched)
      Req.Test.json(conn, document)
    end)
  end

  defp jwk(key, members) do
    {_kty, public_members} = key |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()
    Map.merge(public_members, members)
  end

  defp rsa_jwk(members \\ %{}),
    do: jwk(@signing_key, Map.merge(%{"kid" => @kid, "alg" => "RS256", "use" => "sig"}, members))

  defp ec_jwk(members \\ %{}),
    do: jwk(@ec_key, Map.merge(%{"kid" => @ec_kid, "alg" => "ES256", "use" => "sig"}, members))

  defp token(key, alg, kid) do
    {_jws, token} =
      key |> JOSE.JWT.sign(%{"alg" => alg, "kid" => kid}, claims()) |> JOSE.JWS.compact()

    token
  end

  defp rs256_token, do: token(@signing_key, "RS256", @kid)
  defp es256_token, do: token(@ec_key, "ES256", @ec_kid)

  defp base64url(data), do: Base.url_encode64(data, padding: false)

  # Builds a token by hand, for headers that JOSE does not sign.
  # `sign` gets the signing input and returns the signature bytes.
  defp handmade_token(header, sign) do
    signing_input = base64url(JSON.encode!(header)) <> "." <> base64url(JSON.encode!(claims()))
    signing_input <> "." <> base64url(sign.(signing_input))
  end

  defp rsa_signature(signing_input) do
    {_modules, private_key} = JOSE.JWK.to_key(@signing_key)
    :public_key.sign(signing_input, :sha256, private_key)
  end

  # An ECDSA signature in the JWS form: R || S, each `size` bytes.
  defp ecdsa_signature(signing_input, key, size) do
    {_modules, private_key} = JOSE.JWK.to_key(key)
    der = :public_key.sign(signing_input, :sha256, private_key)
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)
    <<r::unsigned-size(size * 8), s::unsigned-size(size * 8)>>
  end

  defp change_signature(token, change) do
    [header, payload, signature] = String.split(token, ".")

    header <>
      "." <> payload <> "." <> base64url(change.(Base.url_decode64!(signature, padding: false)))
  end

  # Authenticates the token against a JWKS endpoint that serves `jwks`.
  defp authenticate_token(jwks, token) do
    stub_jwks(jwks)
    {:ok, sealed} = WorkOS.Session.seal_session(%{access_token: token}, @cookie_password)
    authenticate(sealed)
  end

  # A rejected token gives the "invalid_jwt" result. It does not raise.
  defp assert_invalid_jwt(jwks, token) do
    result = authenticate_token(jwks, token)

    refute result.authenticated
    assert result.reason == "invalid_jwt"
    assert result.session_id == nil
  end

  # The SDK rejects a token with a header that it does not accept before it
  # reads the JWKS.
  defp assert_invalid_header(jwks, token) do
    assert_invalid_jwt(jwks, token)
    refute_received :jwks_fetched
  end

  describe "raw seal/unseal" do
    test "roundtrips arbitrary data" do
      data = %{"hello" => "world", "count" => 3}

      assert {:ok, sealed} = WorkOS.Session.seal_data(data, @cookie_password)
      assert {:ok, ^data} = WorkOS.Session.unseal_data(sealed, @cookie_password)
    end

    test "derives a key from non-hex passwords" do
      assert {:ok, sealed} = WorkOS.Session.seal_data(%{"a" => 1}, "plain passphrase")
      assert {:ok, %{"a" => 1}} = WorkOS.Session.unseal_data(sealed, "plain passphrase")
    end

    test "fails to unseal with the wrong password" do
      assert {:ok, sealed} = WorkOS.Session.seal_data(%{"a" => 1}, @cookie_password)

      assert {:error, :decryption_failed} =
               WorkOS.Session.unseal_data(sealed, "wrong password")
    end

    test "rejects an empty password" do
      assert {:error, :empty_cookie_password} = WorkOS.Session.seal_data(%{}, "")
      assert {:error, :empty_cookie_password} = WorkOS.Session.unseal_data("abc", "")
    end

    test "rejects garbage sealed input" do
      assert {:error, :invalid_base64} = WorkOS.Session.unseal_data("!!!", @cookie_password)

      assert {:error, :sealed_data_too_short} =
               WorkOS.Session.unseal_data("YWJj", @cookie_password)
    end
  end

  describe "authenticate" do
    test "authenticates a valid sealed session and extracts claims" do
      result = authenticate(sealed_session())

      assert result.authenticated
      assert result.session_id == "session_123"
      assert result.organization_id == "org_123"
      assert result.role == "admin"
      assert result.permissions == ["posts:read"]
      assert result.entitlements == ["audit-logs"]
      assert %WorkOS.User{id: "user_123"} = result.user
      refute result.needs_refresh
    end

    test "flags an expired access token as needing refresh" do
      expired = sealed_session(%{"exp" => System.system_time(:second) - 60})
      result = authenticate(expired)

      refute result.authenticated
      assert result.needs_refresh
      assert result.reason == "session_expired"
      assert result.session_id == "session_123"
    end

    test "reports a missing cookie" do
      result = authenticate(nil)

      refute result.authenticated
      assert result.reason == "no_session_cookie_provided"
    end

    test "reports an invalid cookie" do
      result = authenticate("not-a-session")

      refute result.authenticated
      assert result.reason == "invalid_session_cookie"
    end

    test "reports a cookie without an access token" do
      {:ok, sealed} = WorkOS.Session.seal_session(%{refresh_token: "rt"}, @cookie_password)
      result = authenticate(sealed)

      refute result.authenticated
      assert result.reason == "invalid_jwt"
    end

    test "rejects an access token with an invalid signature" do
      result = authenticate(sealed_session(%{}, key: @other_key))

      refute result.authenticated
      assert result.reason == "invalid_jwt"
      assert result.session_id == nil
    end

    test "rejects an access token signed by an unknown key" do
      result = authenticate(sealed_session(%{}, key: @other_key, kid: "unknown_key"))

      refute result.authenticated
      assert result.reason == "invalid_jwt"
    end

    test "rejects an unsigned access token" do
      header = Base.url_encode64(~s({"alg":"none","kid":"#{@kid}"}), padding: false)
      payload = claims() |> JSON.encode!() |> Base.url_encode64(padding: false)

      {:ok, sealed} =
        WorkOS.Session.seal_session(%{access_token: "#{header}.#{payload}."}, @cookie_password)

      result = authenticate(sealed)

      refute result.authenticated
      assert result.reason == "invalid_jwt"
    end

    test "accepts a user access token with sub_profile user" do
      assert authenticate(sealed_session(%{"sub_profile" => "user"})).authenticated
    end

    test "rejects agent access tokens" do
      result =
        authenticate(
          sealed_session(%{"sub" => "agent_123", "sub_profile" => "ai_agent", "auth_time" => nil})
        )

      refute result.authenticated
      assert result.reason == "invalid_jwt"
    end

    test "rejects widget access tokens" do
      result = authenticate(sealed_session(%{"sub_type" => "authkit"}))

      refute result.authenticated
      assert result.reason == "invalid_jwt"
    end

    test "rejects access tokens without auth_time" do
      result = authenticate(sealed_session(%{"auth_time" => nil}))

      refute result.authenticated
      assert result.reason == "invalid_jwt"
    end

    test "rejects expired non-user access tokens instead of asking for a refresh" do
      expired =
        sealed_session(%{"sub_type" => "authkit", "exp" => System.system_time(:second) - 60})

      result = authenticate(expired)

      refute result.needs_refresh
      assert result.reason == "invalid_jwt"
    end

    test "caches the JWKS across authentications" do
      client = build_client()
      session = WorkOS.Session.new(client, sealed_session(), @cookie_password)

      assert WorkOS.Session.authenticate(session).authenticated
      assert WorkOS.Session.authenticate(session).authenticated

      assert_received :jwks_fetched
      refute_received :jwks_fetched
    end

    test "raises when the JWKS cannot be fetched" do
      Req.Test.stub(WorkOS.Client, fn conn ->
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not found"})
      end)

      assert_raise WorkOS.ApiError, fn -> authenticate(sealed_session()) end
    end

    test "re-raises a failed JWKS fetch without refetching during the cooldown" do
      test_pid = self()

      Req.Test.stub(WorkOS.Client, fn conn ->
        send(test_pid, :jwks_fetched)
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not found"})
      end)

      session = WorkOS.Session.new(build_client(), sealed_session(), @cookie_password)

      assert_raise WorkOS.ApiError, fn -> WorkOS.Session.authenticate(session) end
      assert_raise WorkOS.ApiError, fn -> WorkOS.Session.authenticate(session) end

      assert_received :jwks_fetched
      refute_received :jwks_fetched
    end

    test "concurrent authentications share one JWKS fetch" do
      test_pid = self()

      Req.Test.stub(WorkOS.Client, fn conn ->
        send(test_pid, :jwks_fetched)
        Process.sleep(50)
        Req.Test.json(conn, %{"keys" => [public_jwk(@signing_key)]})
      end)

      session = WorkOS.Session.new(build_client(), sealed_session(), @cookie_password)

      results =
        1..5
        |> Enum.map(fn _ -> Task.async(fn -> WorkOS.Session.authenticate(session) end) end)
        |> Task.await_many()

      assert Enum.all?(results, & &1.authenticated)
      assert_received :jwks_fetched
      refute_received :jwks_fetched
    end
  end

  describe "authenticate with RS256 and ES256 keys" do
    test "authenticates an ES256 access token and extracts claims" do
      result = authenticate_token([ec_jwk()], es256_token())

      assert result.authenticated
      assert result.session_id == "session_123"
      assert result.organization_id == "org_123"
      assert result.permissions == ["posts:read"]
    end

    test "authenticates RS256 and ES256 tokens with a mixed JWKS in both orders" do
      for keys <- [[rsa_jwk(), ec_jwk()], [ec_jwk(), rsa_jwk()]] do
        assert authenticate_token(keys, rs256_token()).authenticated
        assert authenticate_token(keys, es256_token()).authenticated
      end
    end

    test "authenticates tokens that are built by hand" do
      keys = [rsa_jwk(), ec_jwk()]
      rs256 = handmade_token(%{"alg" => "RS256", "kid" => @kid}, &rsa_signature/1)

      es256 =
        handmade_token(%{"alg" => "ES256", "kid" => @ec_kid}, &ecdsa_signature(&1, @ec_key, 32))

      assert authenticate_token(keys, rs256).authenticated
      assert authenticate_token(keys, es256).authenticated
    end

    test "ignores OKP, AKP and unknown key types in the JWKS" do
      other_keys = [
        jwk(@okp_key, %{"kid" => "key_okp", "alg" => "EdDSA", "use" => "sig"}),
        %{
          "kty" => "AKP",
          "kid" => "key_akp",
          "alg" => "ML-DSA-44",
          "use" => "sig",
          "pub" => base64url(:crypto.strong_rand_bytes(1312))
        },
        %{"kty" => "FUTURE", "kid" => "key_future", "alg" => "FUTURE1", "data" => %{"a" => [1]}}
      ]

      for keys <- [other_keys ++ [rsa_jwk(), ec_jwk()], [ec_jwk(), rsa_jwk()] ++ other_keys] do
        assert authenticate_token(keys, rs256_token()).authenticated
        assert authenticate_token(keys, es256_token()).authenticated
      end
    end

    test "ignores JWKS entries that are not usable keys" do
      {:ok, short_x} = Base.url_decode64(ec_jwk()["x"], padding: false)

      unusable = [
        nil,
        "key",
        42,
        [],
        %{},
        Map.delete(rsa_jwk(), "kid"),
        rsa_jwk(%{"kid" => 7}),
        rsa_jwk(%{"kid" => "key_bad_n", "n" => "!!!"}),
        Map.delete(rsa_jwk(%{"kid" => "key_no_e"}), "e"),
        rsa_jwk(%{"kid" => "key_enc", "use" => "enc"}),
        Map.delete(ec_jwk(%{"kid" => "key_no_y"}), "y"),
        ec_jwk(%{"kid" => "key_number_x", "x" => 12}),
        ec_jwk(%{"kid" => "key_short_x", "x" => base64url(binary_part(short_x, 0, 31))}),
        jwk(@p384_key, %{"kid" => "key_p384", "alg" => "ES384", "use" => "sig"})
      ]

      for keys <- [unusable ++ [rsa_jwk(), ec_jwk()], [ec_jwk(), rsa_jwk()] ++ unusable] do
        assert authenticate_token(keys, rs256_token()).authenticated
        assert authenticate_token(keys, es256_token()).authenticated
      end
    end

    test "authenticates with keys that have no alg, use, x5c or x5t#S256 member" do
      keys = [
        Map.take(rsa_jwk(), ["kty", "kid", "n", "e"]),
        Map.take(ec_jwk(), ["kty", "kid", "crv", "x", "y"])
      ]

      assert authenticate_token(keys, rs256_token()).authenticated
      assert authenticate_token(keys, es256_token()).authenticated

      # A null member is the same as no member.
      null_members = %{"alg" => nil, "use" => nil, "x5c" => nil, "x5t#S256" => nil}
      keys = [rsa_jwk(null_members), ec_jwk(null_members)]

      assert authenticate_token(keys, rs256_token()).authenticated
      assert authenticate_token(keys, es256_token()).authenticated
    end

    test "does not read the x5c and x5t#S256 members" do
      certificate = Base.encode64(:crypto.strong_rand_bytes(64))
      thumbprint = base64url(:crypto.hash(:sha256, certificate))

      for members <- [
            %{"x5c" => [certificate], "x5t#S256" => thumbprint},
            %{"x5c" => "not a list", "x5t#S256" => 7}
          ] do
        keys = [rsa_jwk(members), ec_jwk(members)]

        assert authenticate_token(keys, rs256_token()).authenticated
        assert authenticate_token(keys, es256_token()).authenticated
      end
    end

    test "authenticates when an RSA key and an EC key share one kid" do
      shared_kid_token = token(@ec_key, "ES256", @kid)

      for keys <- [[rsa_jwk(), ec_jwk(%{"kid" => @kid})], [ec_jwk(%{"kid" => @kid}), rsa_jwk()]] do
        assert authenticate_token(keys, rs256_token()).authenticated
        assert authenticate_token(keys, shared_kid_token).authenticated
      end
    end

    test "uses the first key when two keys of one type share a kid" do
      other_rsa_jwk = jwk(@other_key, %{"kid" => @kid, "alg" => "RS256", "use" => "sig"})
      other_ec_jwk = jwk(@other_ec_key, %{"kid" => @ec_kid, "alg" => "ES256", "use" => "sig"})

      assert authenticate_token([rsa_jwk(), other_rsa_jwk], rs256_token()).authenticated
      assert_invalid_jwt([other_rsa_jwk, rsa_jwk()], rs256_token())

      assert authenticate_token([ec_jwk(), other_ec_jwk], es256_token()).authenticated
      assert_invalid_jwt([other_ec_jwk, ec_jwk()], es256_token())
    end

    test "rejects a token whose algorithm does not match the type of its key" do
      keys = [rsa_jwk(), ec_jwk()]

      # RS256 header, and the kid of the EC key.
      rs256_header = %{"alg" => "RS256", "kid" => @ec_kid}

      assert_invalid_jwt(keys, token(@signing_key, "RS256", @ec_kid))
      assert_invalid_jwt(keys, handmade_token(rs256_header, &ecdsa_signature(&1, @ec_key, 32)))

      # ES256 header, and the kid of the RSA key.
      es256_header = %{"alg" => "ES256", "kid" => @kid}

      assert_invalid_jwt(keys, token(@ec_key, "ES256", @kid))
      assert_invalid_jwt(keys, handmade_token(es256_header, &rsa_signature/1))
    end

    test "rejects an HMAC token that is signed with a public key as the secret" do
      keys = [rsa_jwk(), ec_jwk()]

      for {key, kid} <- [{@signing_key, @kid}, {@ec_key, @ec_kid}],
          alg <- ["HS256", "HS384", "HS512"] do
        {_type, pem} = key |> JOSE.JWK.to_public() |> JOSE.JWK.to_pem()

        assert_invalid_header(keys, token(JOSE.JWK.from_oct(pem), alg, kid))
      end
    end

    test "rejects an unsigned token for each key type" do
      keys = [rsa_jwk(), ec_jwk()]

      for alg <- ["none", "None", "NONE"], kid <- [@kid, @ec_kid] do
        assert_invalid_header(keys, handmade_token(%{"alg" => alg, "kid" => kid}, fn _ -> "" end))
      end
    end

    test "rejects a correctly signed token whose algorithm is not RS256 or ES256" do
      keys = [
        rsa_jwk(),
        ec_jwk(),
        jwk(@p384_key, %{"kid" => "key_p384", "alg" => "ES384", "use" => "sig"}),
        jwk(@okp_key, %{"kid" => "key_okp", "alg" => "EdDSA", "use" => "sig"})
      ]

      for alg <- ["RS384", "RS512", "PS256", "PS384", "PS512"] do
        assert_invalid_header(keys, token(@signing_key, alg, @kid))
      end

      assert_invalid_header(keys, token(@p384_key, "ES384", "key_p384"))
      assert_invalid_header(keys, token(@okp_key, "EdDSA", "key_okp"))
    end

    test "rejects an algorithm name that is not an exact match" do
      keys = [rsa_jwk(), ec_jwk()]

      for alg <- ["rs256", "Rs256", "RS256 ", ["RS256"]] do
        assert_invalid_header(
          keys,
          handmade_token(%{"alg" => alg, "kid" => @kid}, &rsa_signature/1)
        )
      end

      for alg <- ["es256", "Es256", " ES256", ["ES256"], nil] do
        header = %{"alg" => alg, "kid" => @ec_kid}

        assert_invalid_header(keys, handmade_token(header, &ecdsa_signature(&1, @ec_key, 32)))
      end
    end

    test "rejects a token without a kid that is a string" do
      keys = [rsa_jwk(), ec_jwk()]

      for header <- [%{"alg" => "ES256"}, %{"alg" => "ES256", "kid" => 7}] do
        assert_invalid_header(keys, handmade_token(header, &ecdsa_signature(&1, @ec_key, 32)))
      end
    end

    test "rejects a correctly signed token that has a crit header" do
      keys = [rsa_jwk(), ec_jwk()]

      extensions = [
        %{"crit" => ["urn:example:extension"], "urn:example:extension" => true},
        %{"crit" => ["b64"], "b64" => true},
        %{"crit" => ["exp"]},
        %{"crit" => []},
        %{"crit" => nil}
      ]

      for extension <- extensions do
        rs256_header = Map.merge(%{"alg" => "RS256", "kid" => @kid}, extension)
        es256_header = Map.merge(%{"alg" => "ES256", "kid" => @ec_kid}, extension)

        assert_invalid_header(keys, handmade_token(rs256_header, &rsa_signature/1))

        assert_invalid_header(
          keys,
          handmade_token(es256_header, &ecdsa_signature(&1, @ec_key, 32))
        )
      end
    end

    test "rejects an ES256 token whose kid names a P-384 key" do
      header = %{"alg" => "ES256", "kid" => "key_p384"}
      token = handmade_token(header, &ecdsa_signature(&1, @p384_key, 48))
      short_token = change_signature(token, &binary_part(&1, 0, 64))

      for members <- [%{"alg" => "ES384"}, %{"alg" => "ES256"}, %{}] do
        p384_jwk = jwk(@p384_key, Map.merge(%{"kid" => "key_p384", "use" => "sig"}, members))
        keys = [rsa_jwk(), ec_jwk(), p384_jwk]

        assert_invalid_jwt(keys, token)
        assert_invalid_jwt(keys, short_token)
      end
    end

    test "rejects a token with an unknown kid and fetches the JWKS only once" do
      stub_jwks([rsa_jwk(), ec_jwk()])
      client = build_client()

      authenticate_with_client = fn token ->
        {:ok, sealed} = WorkOS.Session.seal_session(%{access_token: token}, @cookie_password)
        client |> WorkOS.Session.new(sealed, @cookie_password) |> WorkOS.Session.authenticate()
      end

      for _ <- 1..2,
          token <- [token(@ec_key, "ES256", "key_unknown"), token(@signing_key, "RS256", "key_x")] do
        result = authenticate_with_client.(token)

        refute result.authenticated
        assert result.reason == "invalid_jwt"
      end

      # The keys from the one fetch stay in the cache.
      assert authenticate_with_client.(rs256_token()).authenticated
      assert authenticate_with_client.(es256_token()).authenticated

      assert_received :jwks_fetched
      refute_received :jwks_fetched
    end

    test "rejects an ES256 token with a tampered signature or payload" do
      keys = [rsa_jwk(), ec_jwk()]
      token = es256_token()

      # One changed bit in R, then one changed bit in S. The size stays 64 bytes.
      flip_r = fn <<first, rest::binary>> -> <<Bitwise.bxor(first, 1), rest::binary>> end
      flip_s = fn <<rest::binary-size(63), last>> -> <<rest::binary, Bitwise.bxor(last, 1)>> end

      assert_invalid_jwt(keys, change_signature(token, flip_r))
      assert_invalid_jwt(keys, change_signature(token, flip_s))

      [header, _payload, signature] = String.split(token, ".")
      payload = base64url(JSON.encode!(claims(%{"sub" => "user_456"})))
      assert_invalid_jwt(keys, header <> "." <> payload <> "." <> signature)

      # A valid signature from a different P-256 key.
      assert_invalid_jwt(keys, token(@other_ec_key, "ES256", @ec_kid))
    end

    test "rejects an ES256 signature that is not 64 bytes" do
      keys = [rsa_jwk(), ec_jwk()]
      token = es256_token()

      changes = [
        # 63 bytes and 65 bytes.
        &binary_part(&1, 0, 63),
        &(&1 <> <<0>>),
        &(<<0>> <> &1),
        # R and S with one more zero byte each (66 bytes). The value is the same.
        fn <<r::binary-size(32), s::binary-size(32)>> -> <<0, r::binary, 0, s::binary>> end,
        # The ASN.1 DER form of the same signature.
        fn <<r::unsigned-size(256), s::unsigned-size(256)>> ->
          :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
        end,
        &(&1 <> &1),
        fn _signature -> "" end
      ]

      for change <- changes do
        assert_invalid_jwt(keys, change_signature(token, change))
      end
    end

    test "rejects a token whose key is not for signatures or is for another algorithm" do
      assert_invalid_jwt([rsa_jwk(%{"use" => "enc"}), ec_jwk()], rs256_token())
      assert_invalid_jwt([rsa_jwk(), ec_jwk(%{"use" => "enc"})], es256_token())

      for alg <- ["RS384", "PS256", "ES256"] do
        assert_invalid_jwt([rsa_jwk(%{"alg" => alg}), ec_jwk()], rs256_token())
      end

      for alg <- ["ES384", "ES256K", "RS256"] do
        assert_invalid_jwt([rsa_jwk(), ec_jwk(%{"alg" => alg})], es256_token())
      end
    end

    test "rejects a token whose key is malformed" do
      {:ok, x} = Base.url_decode64(ec_jwk()["x"], padding: false)

      malformed_ec_keys = [
        Map.delete(ec_jwk(), "y"),
        Map.delete(ec_jwk(), "crv"),
        ec_jwk(%{"crv" => "P-384"}),
        ec_jwk(%{"x" => 12}),
        ec_jwk(%{"x" => "!!!"}),
        ec_jwk(%{"x" => base64url(binary_part(x, 0, 31))}),
        ec_jwk(%{"x" => base64url(<<0>> <> x)}),
        # A point that is not on the curve.
        ec_jwk(%{"x" => base64url(:crypto.strong_rand_bytes(32))})
      ]

      for key <- malformed_ec_keys do
        assert_invalid_jwt([rsa_jwk(), key], es256_token())
      end

      malformed_rsa_keys = [
        Map.delete(rsa_jwk(), "n"),
        Map.delete(rsa_jwk(), "e"),
        rsa_jwk(%{"n" => "!!!"}),
        rsa_jwk(%{"n" => ""}),
        rsa_jwk(%{"e" => 65_537})
      ]

      for key <- malformed_rsa_keys do
        assert_invalid_jwt([key, ec_jwk()], rs256_token())
      end
    end

    test "rejects a token when the JWKS document has no list of keys" do
      documents = [
        %{},
        %{"keys" => nil},
        %{"keys" => "none"},
        %{"keys" => %{"key_123" => rsa_jwk()}},
        [rsa_jwk(), ec_jwk()],
        "keys"
      ]

      for document <- documents do
        assert_invalid_jwt({:document, document}, rs256_token())
        assert_invalid_jwt({:document, document}, es256_token())
      end

      # A JWKS with an empty list of keys.
      assert_invalid_jwt([], rs256_token())
      assert_invalid_jwt([], es256_token())
    end

    test "rejects a token when the JWKS response is not JSON" do
      Req.Test.stub(WorkOS.Client, fn conn ->
        Plug.Conn.send_resp(conn, 200, "<html>maintenance</html>")
      end)

      {:ok, sealed} =
        WorkOS.Session.seal_session(%{access_token: es256_token()}, @cookie_password)

      result = authenticate(sealed)

      refute result.authenticated
      assert result.reason == "invalid_jwt"
    end

    test "rejects an ES256 token that does not have three segments" do
      keys = [rsa_jwk(), ec_jwk()]
      token = es256_token()
      [header, payload, _signature] = String.split(token, ".")

      assert_invalid_jwt(keys, header <> "." <> payload)
      assert_invalid_jwt(keys, token <> "." <> payload)
    end
  end

  describe "authenticate without a client (deprecated)" do
    test "reads the claims without verifying the signature" do
      sealed = sealed_session(%{}, key: @other_key)

      result =
        nil |> WorkOS.Session.new(sealed, @cookie_password) |> WorkOS.Session.authenticate()

      assert result.authenticated
      assert result.session_id == "session_123"
    end
  end

  describe "refresh" do
    test "exchanges the refresh token and reseals the session" do
      new_access_token = jwt(claims(%{"sid" => "session_456"}))

      stub_api(fn conn ->
        assert conn.request_path == "/user_management/authenticate"

        {:ok, req_body, conn} = Plug.Conn.read_body(conn)
        req_body = JSON.decode!(req_body)
        assert req_body["grant_type"] == "refresh_token"
        assert req_body["refresh_token"] == "refresh_token_123"
        assert req_body["organization_id"] == "org_123"

        Req.Test.json(conn, %{
          "access_token" => new_access_token,
          "refresh_token" => "refresh_token_456",
          "user" => %{"object" => "user", "id" => "user_123", "email" => "user@example.com"}
        })
      end)

      session = WorkOS.Session.new(build_client(), sealed_session(), @cookie_password)

      assert {:ok, %{authenticated: true, sealed_session: resealed}} =
               WorkOS.Session.refresh(session)

      result = authenticate(resealed)
      assert result.authenticated
      assert result.session_id == "session_456"
    end

    test "maps a revoked refresh token to its reason" do
      Req.Test.stub(WorkOS.Client, fn conn ->
        conn
        |> Plug.Conn.put_status(401)
        |> Req.Test.json(%{"code" => "invalid_grant", "message" => "Revoked"})
      end)

      assert {:error, %{reason: "refresh_token_revoked", error: %WorkOS.ApiError{}}} =
               WorkOS.Session.refresh_session(
                 build_client(),
                 sealed_session(),
                 @cookie_password
               )
    end

    test "reports structural problems without calling the API" do
      assert {:error, %{reason: "no_session_cookie_provided"}} =
               WorkOS.Session.refresh_session(build_client(), nil, @cookie_password)

      assert {:error, %{reason: "invalid_session_cookie"}} =
               WorkOS.Session.refresh_session(build_client(), "garbage", @cookie_password)
    end
  end

  describe "get_logout_url" do
    test "builds the logout URL from the session ID" do
      session = WorkOS.Session.new(build_client(), sealed_session(), @cookie_password)

      assert {:ok, url} = WorkOS.Session.get_logout_url(session)
      assert url =~ "/user_management/sessions/logout"
      assert url =~ "session_id=session_123"
    end

    test "appends return_to when given" do
      session = WorkOS.Session.new(build_client(), sealed_session(), @cookie_password)

      assert {:ok, url} =
               WorkOS.Session.get_logout_url(session, return_to: "https://example.com/goodbye")

      assert url =~ "return_to=" <> URI.encode_www_form("https://example.com/goodbye")
    end

    test "works for an expired session" do
      expired = sealed_session(%{"exp" => System.system_time(:second) - 60})
      session = WorkOS.Session.new(build_client(), expired, @cookie_password)

      assert {:ok, url} = WorkOS.Session.get_logout_url(session)
      assert url =~ "session_id=session_123"
    end
  end

  test "seal_session_from_auth_response produces an authenticatable session" do
    response = %WorkOS.AuthenticateResponse{
      access_token: jwt(claims()),
      refresh_token: "refresh_token_123",
      user: %WorkOS.User{id: "user_123", email: "user@example.com"}
    }

    assert {:ok, sealed} =
             WorkOS.Session.seal_session_from_auth_response(response, @cookie_password)

    result = authenticate(sealed)
    assert result.authenticated
    assert %WorkOS.User{id: "user_123"} = result.user
  end

  describe "authenticate with jwt_issuer" do
    @issuer "https://api.workos.com/user_management/client_123"

    defp authenticate_with_issuer(jwt_issuer, claim_overrides) do
      stub_api(fn conn -> Plug.Conn.send_resp(conn, 500, "") end)

      WorkOS.Client.new(
        api_key: "sk_test_key",
        client_id: "client_#{System.unique_integer([:positive])}",
        jwt_issuer: jwt_issuer,
        req_options: [plug: {Req.Test, WorkOS.Client}]
      )
      |> WorkOS.Session.new(sealed_session(claim_overrides), @cookie_password)
      |> WorkOS.Session.authenticate()
    end

    test "accepts a token whose iss matches" do
      assert %{authenticated: true} = authenticate_with_issuer(@issuer, %{"iss" => @issuer})
    end

    test "accepts any issuer in a list" do
      assert %{authenticated: true} =
               authenticate_with_issuer(["https://auth.example.com", @issuer], %{"iss" => @issuer})
    end

    test "rejects a token with a different or missing iss" do
      assert %{authenticated: false, reason: "invalid_jwt"} =
               authenticate_with_issuer(@issuer, %{"iss" => "https://other.example.com"})

      assert %{authenticated: false, reason: "invalid_jwt"} =
               authenticate_with_issuer(@issuer, %{})
    end

    test "splits comma-separated issuers" do
      client = WorkOS.Client.new(api_key: "sk_test_key", jwt_issuer: " a , b,")
      assert client.jwt_issuer == ["a", "b"]
    end
  end
end
