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
  @p521_key JOSE.JWK.generate_key({:ec, "P-521"})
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

  defp p384_jwk(members \\ %{}),
    do: jwk(@p384_key, Map.merge(%{"kid" => "key_p384", "use" => "sig"}, members))

  defp p521_jwk(members \\ %{}),
    do: jwk(@p521_key, Map.merge(%{"kid" => "key_p521", "use" => "sig"}, members))

  defp okp_jwk(members \\ %{}),
    do: jwk(@okp_key, Map.merge(%{"kid" => "key_okp", "use" => "sig"}, members))

  # A key with the members that give the key type only. It has no alg member.
  defp bare(jwk), do: Map.take(jwk, ["kty", "kid", "crv", "n", "e", "x", "y"])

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

  # An RSASSA-PSS signature. The salt has the size of the digest.
  defp rsa_pss_signature(signing_input, digest) do
    {_modules, private_key} = JOSE.JWK.to_key(@signing_key)

    :public_key.sign(signing_input, digest, private_key,
      rsa_padding: :rsa_pkcs1_pss_padding,
      rsa_pss_saltlen: -1,
      rsa_mgf1_md: digest
    )
  end

  # An ECDSA signature in the JWS form: R || S, each `size` bytes.
  defp ecdsa_signature(signing_input, key, size, digest \\ :sha256) do
    {_modules, private_key} = JOSE.JWK.to_key(key)
    der = :public_key.sign(signing_input, digest, private_key)
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)
    <<r::unsigned-size(size * 8), s::unsigned-size(size * 8)>>
  end

  # An EdDSA key pair from :crypto: the public JWK and a function that signs.
  defp eddsa_key(curve, crv, kid) do
    {public_key, private_key} = :crypto.generate_key(:eddsa, curve)
    jwk = %{"kty" => "OKP", "crv" => crv, "kid" => kid, "x" => base64url(public_key)}
    {jwk, &:crypto.sign(:eddsa, :none, &1, [private_key, curve])}
  end

  defp oct_jwk(secret, members),
    do: Map.merge(%{"kty" => "oct", "kid" => "key_oct", "k" => base64url(secret)}, members)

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

  # Runs `fun` in this process. Returns the key of each call of the function
  # that the jose library uses to export an EC key. A trace of this process
  # gives the calls.
  defp exported_ec_keys(fun) do
    export = {:jose_jwk_kty_ec, :to_map, 2}
    test_pid = self()

    tracer =
      spawn_link(fn ->
        receive do
          :report -> send(test_pid, {:traced, Process.info(self(), :messages)})
        end
      end)

    :erlang.trace_pattern(export, true, [:local])
    :erlang.trace(test_pid, true, [:call, {:tracer, tracer}])

    try do
      fun.()
    after
      :erlang.trace(test_pid, false, [:call])
      :erlang.trace_pattern(export, false, [:local])
    end

    delivered = :erlang.trace_delivered(test_pid)
    assert_receive {:trace_delivered, ^test_pid, ^delivered}, 1_000
    send(tracer, :report)
    assert_receive {:traced, {:messages, messages}}, 1_000

    for {:trace, ^test_pid, :call, {_module, _name, [key, _fields]}} <- messages, do: key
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

    test "rejects an access token that has no exp claim" do
      token = claims() |> Map.delete("exp") |> jwt()
      {:ok, sealed} = WorkOS.Session.seal_session(%{access_token: token}, @cookie_password)

      result = authenticate(sealed)

      refute result.authenticated
      refute result.needs_refresh
      assert result.reason == "invalid_jwt"
      assert result.session_id == nil
    end

    test "rejects an access token that has a null exp claim" do
      result = authenticate(sealed_session(%{"exp" => nil}))

      refute result.authenticated
      refute result.needs_refresh
      assert result.reason == "invalid_jwt"
      assert result.session_id == nil
    end

    test "rejects an access token when the exp claim is not a number" do
      exp = Integer.to_string(System.system_time(:second) + 3600)
      result = authenticate(sealed_session(%{"exp" => exp}))

      refute result.authenticated
      refute result.needs_refresh
      assert result.reason == "invalid_jwt"
      assert result.session_id == nil
    end

    test "authenticates an access token that has an exp claim in the future" do
      result = authenticate(sealed_session(%{"exp" => System.system_time(:second) + 60}))

      assert result.authenticated
      refute result.needs_refresh
      assert result.reason == nil
      assert result.session_id == "session_123"
    end

    test "reports session_expired for a fractional exp claim in the past" do
      expired = sealed_session(%{"exp" => System.system_time(:second) - 60.5})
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

  describe "authenticate with the keys of the JWKS" do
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

    test "authenticates an RS256 token for an RSA key of 2048, 3072 and 4096 bits" do
      for bits <- [2048, 3072, 4096] do
        key = JOSE.JWK.generate_key({:rsa, bits})
        public_jwk = jwk(key, %{"kid" => @kid})

        assert byte_size(Base.url_decode64!(public_jwk["n"], padding: false)) == div(bits, 8)

        for members <- [%{}, %{"alg" => "RS256", "use" => "sig"}] do
          result = authenticate_token([Map.merge(public_jwk, members)], token(key, "RS256", @kid))

          assert result.authenticated
          assert result.session_id == "session_123"
        end
      end
    end

    test "authenticates a token for each algorithm that jose verifies with the type of the key" do
      k256_key = JOSE.JWK.generate_key({:ec, "secp256k1"})

      # The keys have no alg member. Thus the type and the curve of the key
      # give the algorithms.
      keys = [
        bare(rsa_jwk()),
        bare(ec_jwk()),
        bare(p384_jwk()),
        bare(p521_jwk()),
        bare(okp_jwk()),
        jwk(k256_key, %{"kid" => "key_k256"})
      ]

      tokens =
        for(
          alg <- ["RS256", "RS384", "RS512", "PS256", "PS384", "PS512"],
          do: token(@signing_key, alg, @kid)
        ) ++
          [
            token(@ec_key, "ES256", @ec_kid),
            token(@p384_key, "ES384", "key_p384"),
            token(@p521_key, "ES512", "key_p521"),
            token(k256_key, "ES256K", "key_k256"),
            token(@okp_key, "EdDSA", "key_okp"),
            token(@okp_key, "Ed25519", "key_okp")
          ]

      for token <- tokens do
        result = authenticate_token(keys, token)

        assert result.authenticated, "no authentication for #{JOSE.JWS.peek_protected(token)}"
        assert result.session_id == "session_123"
      end
    end

    test "authenticates tokens of other algorithms that are built by hand" do
      {ed25519_jwk, ed25519_sign} = eddsa_key(:ed25519, "Ed25519", "key_ed25519")
      keys = [bare(rsa_jwk()), bare(p384_jwk()), bare(p521_jwk()), ed25519_jwk]

      tokens = [
        handmade_token(%{"alg" => "PS256", "kid" => @kid}, &rsa_pss_signature(&1, :sha256)),
        handmade_token(%{"alg" => "PS384", "kid" => @kid}, &rsa_pss_signature(&1, :sha384)),
        handmade_token(%{"alg" => "PS512", "kid" => @kid}, &rsa_pss_signature(&1, :sha512)),
        handmade_token(
          %{"alg" => "ES384", "kid" => "key_p384"},
          &ecdsa_signature(&1, @p384_key, 48, :sha384)
        ),
        handmade_token(
          %{"alg" => "ES512", "kid" => "key_p521"},
          &ecdsa_signature(&1, @p521_key, 66, :sha512)
        ),
        handmade_token(%{"alg" => "EdDSA", "kid" => "key_ed25519"}, ed25519_sign),
        handmade_token(%{"alg" => "Ed25519", "kid" => "key_ed25519"}, ed25519_sign)
      ]

      for token <- tokens do
        assert authenticate_token(keys, token).authenticated,
               "no authentication for #{JOSE.JWS.peek_protected(token)}"
      end
    end

    # The jose library verifies with an Ed448 key from release 1.11.13.
    test "authenticates an EdDSA token for an Ed448 key" do
      ed448_key = JOSE.JWK.generate_key({:okp, :Ed448})
      {handmade_jwk, sign} = eddsa_key(:ed448, "Ed448", "key_handmade")
      keys = [jwk(ed448_key, %{"kid" => "key_ed448"}), handmade_jwk]

      tokens = [
        token(ed448_key, "EdDSA", "key_ed448"),
        token(ed448_key, "Ed448", "key_ed448"),
        handmade_token(%{"alg" => "EdDSA", "kid" => "key_handmade"}, sign),
        handmade_token(%{"alg" => "Ed448", "kid" => "key_handmade"}, sign)
      ]

      for token <- tokens do
        assert authenticate_token(keys, token).authenticated,
               "no authentication for #{JOSE.JWS.peek_protected(token)}"
      end

      # An Ed448 signature for a token that names the Ed25519 algorithm.
      assert_invalid_jwt(
        keys,
        handmade_token(%{"alg" => "Ed25519", "kid" => "key_handmade"}, sign)
      )
    end

    test "ignores AKP keys and unknown key types in the JWKS, and uses the OKP key" do
      other_keys = [
        okp_jwk(%{"alg" => "EdDSA"}),
        %{
          "kty" => "AKP",
          "kid" => "key_akp",
          "alg" => "ML-DSA-44",
          "use" => "sig",
          "pub" => base64url(:crypto.strong_rand_bytes(1312))
        },
        %{"kty" => "FUTURE", "kid" => "key_future", "alg" => "FUTURE1", "data" => %{"a" => [1]}},
        ec_jwk(%{"kid" => "key_crv", "crv" => "P-999"})
      ]

      for keys <- [other_keys ++ [rsa_jwk(), ec_jwk()], [ec_jwk(), rsa_jwk()] ++ other_keys] do
        assert authenticate_token(keys, rs256_token()).authenticated
        assert authenticate_token(keys, es256_token()).authenticated
        assert authenticate_token(keys, token(@okp_key, "EdDSA", "key_okp")).authenticated
      end
    end

    test "rejects a token whose kid names a key that the verifier skips" do
      keys = [
        rsa_jwk(),
        ec_jwk(),
        %{
          "kty" => "AKP",
          "kid" => "key_akp",
          "alg" => "ML-DSA-44",
          "pub" => base64url(:crypto.strong_rand_bytes(1312))
        },
        %{"kty" => "FUTURE", "kid" => "key_future", "alg" => "RS256", "n" => rsa_jwk()["n"]},
        ec_jwk(%{"kid" => "key_crv", "crv" => "P-999"}),
        rsa_jwk(%{"kid" => "key_enc", "use" => "enc"}),
        oct_jwk(:crypto.strong_rand_bytes(32), %{"alg" => "RS256"})
      ]

      for kid <- ["key_akp", "key_future", "key_crv", "key_enc", "key_oct"] do
        assert_invalid_jwt(keys, token(@signing_key, "RS256", kid))
        assert_invalid_jwt(keys, token(@ec_key, "ES256", kid))
      end

      # The algorithm of the AKP key. The jose release of the lock file does
      # not know it.
      ml_dsa_header = %{"alg" => "ML-DSA-44", "kid" => "key_akp"}

      assert_invalid_jwt(
        keys,
        handmade_token(ml_dsa_header, fn _ -> :crypto.strong_rand_bytes(2420) end)
      )

      assert authenticate_token(keys, rs256_token()).authenticated
      assert authenticate_token(keys, es256_token()).authenticated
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
        ec_jwk(%{"kid" => "key_crv", "crv" => "P-999"}),
        rsa_jwk(%{"kid" => "key_number_alg", "alg" => 7}),
        rsa_jwk(%{"kid" => "key_list_alg", "alg" => ["RS256"]}),
        okp_jwk(%{"kid" => "key_short_okp", "x" => base64url(:crypto.strong_rand_bytes(31))}),
        Map.delete(okp_jwk(%{"kid" => "key_okp_no_crv"}), "crv"),
        okp_jwk(%{"kid" => "key_okp_crv", "crv" => "X25519"}),
        %{"kty" => "AKP", "kid" => "key_akp_no_pub", "alg" => "ML-DSA-44"},
        %{"kty" => "oct", "kid" => "key_oct_no_k"},
        oct_jwk(:crypto.strong_rand_bytes(32), %{}),
        %{"kty" => 7, "kid" => "key_number_kty"},
        %{"kid" => "key_no_kty", "n" => rsa_jwk()["n"], "e" => rsa_jwk()["e"]}
      ]

      for keys <- [unusable ++ [rsa_jwk(), ec_jwk()], [ec_jwk(), rsa_jwk()] ++ unusable] do
        assert authenticate_token(keys, rs256_token()).authenticated
        assert authenticate_token(keys, es256_token()).authenticated
      end
    end

    # `JOSE.JWK.to_public/1` does not return for a JWK that is a set of keys. If
    # the jose library gets the `keys` member, this test stops at the time limit.
    @tag timeout: 10_000
    test "skips a JWKS entry that is a set of keys" do
      key_sets = [
        %{"kid" => "key_set", "keys" => [rsa_jwk(), ec_jwk()]},
        %{"kid" => @kid, "keys" => []},
        %{"kid" => @ec_kid, "keys" => [%{"keys" => [ec_jwk()]}]}
      ]

      for keys <- [key_sets ++ [rsa_jwk(), ec_jwk()], [ec_jwk(), rsa_jwk()] ++ key_sets] do
        assert authenticate_token(keys, rs256_token()).authenticated
        assert authenticate_token(keys, es256_token()).authenticated
      end

      assert_invalid_jwt(key_sets, rs256_token())
      assert_invalid_jwt(key_sets, token(@signing_key, "RS256", "key_set"))
    end

    test "skips a key whose alg member does not fit its type" do
      # Each first key has the kid of a good key, and it names the algorithm of
      # that key.
      wrong_keys = [
        ec_jwk(%{"kid" => @kid, "alg" => "RS256"}),
        okp_jwk(%{"kid" => @kid, "alg" => "RS256"}),
        rsa_jwk(%{"kid" => @ec_kid, "alg" => "ES256"}),
        p384_jwk(%{"kid" => @ec_kid, "alg" => "ES256"}),
        Map.delete(p521_jwk(%{"kid" => @ec_kid, "alg" => "ES256"}), "use")
      ]

      keys = wrong_keys ++ [rsa_jwk(), ec_jwk()]

      assert authenticate_token(keys, rs256_token()).authenticated
      assert authenticate_token(keys, es256_token()).authenticated

      assert_invalid_jwt(wrong_keys, rs256_token())
      assert_invalid_jwt(wrong_keys, es256_token())
      assert_invalid_jwt(wrong_keys, token(@p384_key, "ES384", @ec_kid))

      # The P-384 key signs a token that names the algorithm of its alg member.
      es256_header = %{"alg" => "ES256", "kid" => @ec_kid}

      assert_invalid_jwt(
        wrong_keys,
        handmade_token(es256_header, &ecdsa_signature(&1, @p384_key, 48))
      )
    end

    # The jose library reads each of these entries as a key. Each entry has the
    # kid of a good key.
    test "skips a key with a malformed member that has the kid of a good key" do
      other_n = jwk(@other_key, %{})["n"]

      malformed_rsa_keys = [
        rsa_jwk(%{"n" => ""}),
        rsa_jwk(%{"e" => ""}),
        rsa_jwk(%{"n" => []}),
        rsa_jwk(%{"e" => [""]}),
        # The modulus of another key, as a list and as a list of characters.
        rsa_jwk(%{"n" => [other_n]}),
        rsa_jwk(%{"n" => String.to_charlist(other_n)})
      ]

      for key <- malformed_rsa_keys do
        assert authenticate_token([key, rsa_jwk(), ec_jwk()], rs256_token()).authenticated
        assert authenticate_token([ec_jwk(), rsa_jwk(), key], rs256_token()).authenticated
        assert_invalid_jwt([key, ec_jwk()], rs256_token())
        assert_invalid_jwt([key, ec_jwk()], token(@other_key, "RS256", @kid))
      end

      # A member that is a list is not a member of a key.
      assert_invalid_jwt([rsa_jwk(%{"n" => [rsa_jwk()["n"]]})], rs256_token())
      assert_invalid_jwt([ec_jwk(%{"x" => [ec_jwk()["x"]]})], es256_token())

      # The library ignores a zero byte at the start of the modulus. Such a key
      # stays a usable key.
      n = Base.url_decode64!(rsa_jwk()["n"], padding: false)
      long_n_jwk = rsa_jwk(%{"n" => base64url(<<0>> <> n)})

      assert authenticate_token([long_n_jwk], rs256_token()).authenticated

      # The coordinates of another key. The limit between x and y is not in the
      # middle of the bytes.
      cases = [
        {@other_ec_key, @ec_key, "ES256", @ec_kid, 32},
        {JOSE.JWK.generate_key({:ec, "P-384"}), @p384_key, "ES384", "key_p384", 48}
      ]

      for {other_key, good_key, alg, kid, size} <- cases,
          x_size <- [0, size - 1, size + 1, 2 * size] do
        other_jwk = jwk(other_key, %{"kid" => kid})

        point =
          Base.url_decode64!(other_jwk["x"], padding: false) <>
            Base.url_decode64!(other_jwk["y"], padding: false)

        key =
          Map.merge(other_jwk, %{
            "x" => base64url(binary_part(point, 0, x_size)),
            "y" => base64url(binary_part(point, x_size, 2 * size - x_size))
          })

        good_jwk = jwk(good_key, %{"kid" => kid})

        assert authenticate_token([key, good_jwk], token(good_key, alg, kid)).authenticated
        assert_invalid_jwt([key, rsa_jwk()], token(other_key, alg, kid))
      end
    end

    # The jose library reads coordinates that have the size of another curve. A
    # coordinate must have the size of the curve of its key (RFC 7518, section
    # 6.2.1.2). Each of these entries has the kid of a good key.
    test "skips a key whose coordinates have the size of another curve" do
      cases = [
        # {good key, JWK of the good key, algorithm, keys that give coordinates}
        {@ec_key, ec_jwk(), "ES256", [@p384_key, @p521_key]},
        {@p384_key, p384_jwk(), "ES384", [@ec_key, @p521_key]},
        {@p521_key, p521_jwk(), "ES512", [@ec_key, @p384_key]}
      ]

      for {good_key, good_jwk, alg, other_keys} <- cases,
          other_key <- other_keys,
          members <- [%{}, %{"alg" => alg}, %{"alg" => nil, "use" => nil}] do
        coordinates = Map.take(jwk(other_key, %{}), ["x", "y"])
        key = good_jwk |> Map.merge(coordinates) |> Map.merge(members)
        token = token(good_key, alg, good_jwk["kid"])

        assert authenticate_token([key, good_jwk], token).authenticated
        assert authenticate_token([good_jwk, key], token).authenticated
        assert_invalid_jwt([key, rsa_jwk()], token)
      end

      # The key that gives the coordinates signs a token. The token names the
      # algorithm of the curve that the entry names.
      p256_as_p384 = ec_jwk(%{"kid" => "key_p384", "crv" => "P-384", "alg" => nil})
      p384_as_p256 = p384_jwk(%{"kid" => @ec_kid, "crv" => "P-256"})
      es384_header = %{"alg" => "ES384", "kid" => "key_p384"}
      es256_header = %{"alg" => "ES256", "kid" => @ec_kid}

      assert_invalid_jwt(
        [p256_as_p384],
        handmade_token(es384_header, &ecdsa_signature(&1, @ec_key, 48, :sha384))
      )

      assert_invalid_jwt(
        [p384_as_p256],
        handmade_token(es256_header, &ecdsa_signature(&1, @p384_key, 48))
      )
    end

    # The verifier makes a new private key to get the coordinate size of a
    # curve. A jose release before 1.11.11 cannot export an EC private key that
    # Erlang/OTP 28.0.4 or a later release makes. With such a release, a
    # verifier that exports the new key skips each EC key of the JWKS. The jose
    # release of the lock file exports the key, so a verdict cannot show this
    # fault. Thus the test reads each key that the verifier exports.
    test "exports only public keys when it reads the EC keys of the JWKS" do
      keys = [ec_jwk(), p384_jwk(), p521_jwk(), rsa_jwk()]
      token = es256_token()

      exported =
        exported_ec_keys(fn -> assert authenticate_token(keys, token).authenticated end)

      assert exported != []
      assert Enum.all?(exported, &match?({{:ECPoint, _point}, _curve}, &1))
    end

    test "skips an oct key that has the kid of another key" do
      secret = :crypto.strong_rand_bytes(64)

      for members <- [%{}, %{"alg" => "RS256", "use" => "sig"}, %{"alg" => "ES256"}] do
        keys = [
          oct_jwk(secret, Map.put(members, "kid", @kid)),
          oct_jwk(secret, Map.put(members, "kid", @ec_kid)),
          rsa_jwk(),
          ec_jwk()
        ]

        assert authenticate_token(keys, rs256_token()).authenticated
        assert authenticate_token(keys, es256_token()).authenticated
      end
    end

    test "does not read the private members and the keys member of a JWKS entry" do
      {_kty, private_rsa_jwk} = JOSE.JWK.to_map(@signing_key)
      {_kty, private_ec_jwk} = JOSE.JWK.to_map(@ec_key)

      assert is_binary(private_rsa_jwk["d"]) and is_binary(private_ec_jwk["d"])

      member_sets = [
        # The correct private members, then private members that are malformed.
        {Map.drop(private_rsa_jwk, ["kty", "n", "e"]), Map.take(private_ec_jwk, ["d"])},
        {%{"d" => 7, "p" => 7, "q" => "!!!", "oth" => "text"}, %{"d" => 7}},
        {%{"d" => "!!!"}, %{"d" => "!!!"}},
        {%{"d" => base64url(:crypto.strong_rand_bytes(255))}, %{"d" => base64url(<<1>>)}},
        {%{"keys" => "text"}, %{"keys" => "text"}},
        {%{"keys" => [ec_jwk()]}, %{"keys" => [%{"kty" => 7}]}}
      ]

      for {rsa_members, ec_members} <- member_sets do
        keys = [rsa_jwk(rsa_members), ec_jwk(ec_members)]

        assert authenticate_token(keys, rs256_token()).authenticated
        assert authenticate_token(keys, es256_token()).authenticated
        assert_invalid_jwt(keys, token(@other_key, "RS256", @kid))
        assert_invalid_jwt(keys, token(@other_ec_key, "ES256", @ec_kid))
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

      # A null alg member, and a use member that is not null.
      keys = [rsa_jwk(%{"alg" => nil}), ec_jwk(%{"alg" => nil})]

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

      # The same keys with no alg member. The type of each key gives its
      # algorithms.
      bare_keys = [bare(rsa_jwk()), bare(ec_jwk(%{"kid" => @kid}))]

      for keys <- [bare_keys, Enum.reverse(bare_keys)] do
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

    test "uses the first key of a kid that verifies the algorithm of the token" do
      # The first key names RS256. The second key has no alg member.
      keys = [rsa_jwk(), jwk(@other_key, %{"kid" => @kid})]

      assert authenticate_token(keys, rs256_token()).authenticated
      assert_invalid_jwt(keys, token(@other_key, "RS256", @kid))
      assert authenticate_token(keys, token(@other_key, "PS256", @kid)).authenticated
      assert_invalid_jwt(keys, token(@signing_key, "PS256", @kid))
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

    test "rejects a token whose algorithm does not fit the type of a key with no alg member" do
      keys = [bare(rsa_jwk()), bare(ec_jwk()), bare(p384_jwk()), bare(okp_jwk())]

      signers = [
        {@signing_key, "RS256", @kid},
        {@signing_key, "PS256", @kid},
        {@ec_key, "ES256", @ec_kid},
        {@p384_key, "ES384", "key_p384"},
        {@okp_key, "EdDSA", "key_okp"}
      ]

      # Each good token verifies with its key. With the kid of a key of another
      # type or curve, it does not.
      for {key, alg, own_kid} <- signers, kid <- [@kid, @ec_kid, "key_p384", "key_okp"] do
        signed = token(key, alg, kid)

        if kid == own_kid,
          do: assert(authenticate_token(keys, signed).authenticated),
          else: assert_invalid_jwt(keys, signed)
      end

      # Another algorithm in the header, and the signature of the key that the
      # kid names.
      for alg <- ["RS256", "RS384", "PS256", "EdDSA", "Ed25519", "ES384", "ES512", "ES256K"] do
        header = %{"alg" => alg, "kid" => @ec_kid}

        assert_invalid_jwt(keys, handmade_token(header, &ecdsa_signature(&1, @ec_key, 32)))
      end

      for alg <- ["ES256", "ES384", "ES512", "EdDSA"] do
        header = %{"alg" => alg, "kid" => @kid}

        assert_invalid_jwt(keys, handmade_token(header, &rsa_signature/1))
      end

      {_jws, eddsa_token} =
        @okp_key
        |> JOSE.JWT.sign(%{"alg" => "EdDSA", "kid" => "key_okp"}, claims())
        |> JOSE.JWS.compact()

      [_header, payload, signature] = String.split(eddsa_token, ".")

      for alg <- ["ES256", "RS256", "PS256", "Ed448"] do
        header = base64url(JSON.encode!(%{"alg" => alg, "kid" => "key_okp"}))

        assert_invalid_jwt(keys, header <> "." <> payload <> "." <> signature)
      end
    end

    test "rejects an HMAC token that is signed with a public key as the secret" do
      keys = [rsa_jwk(), ec_jwk()]

      for {key, kid} <- [{@signing_key, @kid}, {@ec_key, @ec_kid}],
          alg <- ["HS256", "HS384", "HS512"] do
        {_type, pem} = key |> JOSE.JWK.to_public() |> JOSE.JWK.to_pem()

        assert_invalid_header(keys, token(JOSE.JWK.from_oct(pem), alg, kid))
      end
    end

    test "rejects an HMAC token for each key type and each form of the public key" do
      public_keys = [
        {@signing_key, @kid, rsa_jwk()},
        {@ec_key, @ec_kid, ec_jwk()},
        {@p384_key, "key_p384", p384_jwk()},
        {@okp_key, "key_okp", okp_jwk()}
      ]

      for {key, kid, public_jwk} <- public_keys, alg <- ["HS256", "HS384", "HS512"] do
        {_type, pem} = key |> JOSE.JWK.to_public() |> JOSE.JWK.to_pem()
        [{_type, der, _cipher}] = :public_key.pem_decode(pem)

        raw =
          ["n", "x", "y"]
          |> Enum.map(&public_jwk[&1])
          |> Enum.reject(&is_nil/1)
          |> Enum.map_join(&Base.url_decode64!(&1, padding: false))

        secrets = [pem, der, raw, public_jwk["n"] || public_jwk["x"], JSON.encode!(public_jwk)]

        # The keys of the JWKS: with their usual members, with no alg member,
        # and with an alg member that names the HMAC algorithm.
        for secret <- secrets,
            members <- [%{}, %{"alg" => nil}, %{"alg" => alg}] do
          keys = [Map.merge(public_jwk, members), rsa_jwk(), ec_jwk()]

          assert_invalid_header(keys, token(JOSE.JWK.from_oct(secret), alg, kid))
        end
      end
    end

    test "rejects a MAC token when the JWKS has an oct key with the kid of the token" do
      secret = :crypto.strong_rand_bytes(64)
      oct_key = JOSE.JWK.from_oct(secret)

      for members <- [%{}, %{"use" => "sig"}, %{"alg" => "HS256", "use" => "sig"}],
          alg <- ["HS256", "HS384", "HS512"] do
        keys = [rsa_jwk(), oct_jwk(secret, members), ec_jwk()]

        named_keys = [oct_jwk(secret, Map.put(members, "alg", alg))]

        assert_invalid_header(keys, token(oct_key, alg, "key_oct"))
        assert_invalid_header(named_keys, token(oct_key, alg, "key_oct"))
      end

      # The jose library has one more MAC algorithm, and its class is not the
      # HMAC class. Thus the SDK reads the JWKS for this token. The oct key is
      # not a candidate.
      secret = :crypto.strong_rand_bytes(32)
      header = %{"alg" => "Poly1305", "kid" => "key_oct"}

      {_jws, poly1305_token} =
        secret
        |> JOSE.JWK.from_oct()
        |> JOSE.JWS.sign(JSON.encode!(claims()), header)
        |> JOSE.JWS.compact()

      for members <- [%{}, %{"alg" => "Poly1305"}, %{"alg" => "Poly1305", "use" => "sig"}] do
        assert_invalid_jwt([rsa_jwk(), oct_jwk(secret, members), ec_jwk()], poly1305_token)
      end
    end

    test "rejects an unsigned token for each key type" do
      keys = [rsa_jwk(), ec_jwk()]

      for alg <- ["none", "None", "NONE"], kid <- [@kid, @ec_kid] do
        assert_invalid_header(keys, handmade_token(%{"alg" => alg, "kid" => kid}, fn _ -> "" end))
      end
    end

    test "rejects an unsigned token when a key has no alg member or names the alg none" do
      unsigned_token = handmade_token(%{"alg" => "none", "kid" => @kid}, fn _ -> "" end)
      signed_token = change_signature(unsigned_token, fn _ -> rsa_signature("none") end)

      for members <- [%{"alg" => nil}, %{"alg" => "none"}, %{"alg" => "none", "use" => nil}],
          token <- [unsigned_token, signed_token] do
        assert_invalid_header([rsa_jwk(members), ec_jwk(Map.put(members, "kid", @kid))], token)
      end
    end

    test "authenticates a correctly signed token only when its algorithm is the alg member of its key" do
      keys = [
        rsa_jwk(),
        ec_jwk(),
        jwk(@p384_key, %{"kid" => "key_p384", "alg" => "ES384", "use" => "sig"}),
        jwk(@okp_key, %{"kid" => "key_okp", "alg" => "EdDSA", "use" => "sig"}),
        rsa_jwk(%{"kid" => "key_rs384", "alg" => "RS384"}),
        rsa_jwk(%{"kid" => "key_ps256", "alg" => "PS256"}),
        p521_jwk(%{"alg" => "ES512"}),
        okp_jwk(%{"kid" => "key_ed25519", "alg" => "Ed25519"})
      ]

      # The RSA key names RS256. The token must use that algorithm.
      for alg <- ["RS384", "RS512", "PS256", "PS384", "PS512"] do
        assert_invalid_jwt(keys, token(@signing_key, alg, @kid))
      end

      # Ed25519 is another name of the algorithm of the OKP key. The key names
      # EdDSA.
      assert_invalid_jwt(keys, token(@okp_key, "Ed25519", "key_okp"))
      assert_invalid_jwt(keys, token(@okp_key, "EdDSA", "key_ed25519"))
      assert_invalid_jwt(keys, token(@signing_key, "RS256", "key_rs384"))
      assert_invalid_jwt(keys, token(@signing_key, "RS256", "key_ps256"))

      assert authenticate_token(keys, token(@p384_key, "ES384", "key_p384")).authenticated
      assert authenticate_token(keys, token(@okp_key, "EdDSA", "key_okp")).authenticated
      assert authenticate_token(keys, token(@signing_key, "RS384", "key_rs384")).authenticated
      assert authenticate_token(keys, token(@signing_key, "PS256", "key_ps256")).authenticated
      assert authenticate_token(keys, token(@p521_key, "ES512", "key_p521")).authenticated
      assert authenticate_token(keys, token(@okp_key, "Ed25519", "key_ed25519")).authenticated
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

    test "rejects an ECDSA token whose kid names a key on another curve" do
      cases = [
        # {algorithm of the header, digest, key, kid, size of a coordinate}
        {"ES384", :sha384, @ec_key, @ec_kid, 32},
        {"ES512", :sha512, @ec_key, @ec_kid, 32},
        {"ES256", :sha256, @p384_key, "key_p384", 48},
        {"ES512", :sha512, @p384_key, "key_p384", 48},
        {"ES256", :sha256, @p521_key, "key_p521", 66},
        {"ES384", :sha384, @p521_key, "key_p521", 66}
      ]

      for {alg, digest, key, kid, size} <- cases do
        header = %{"alg" => alg, "kid" => kid}
        # The signature of the key that the kid names, in the size of its curve.
        token = handmade_token(header, &ecdsa_signature(&1, key, size, digest))
        # The same R and S in the size that the algorithm of the header has.
        header_size = %{"ES256" => 32, "ES384" => 48, "ES512" => 66}[alg]

        resized_token =
          handmade_token(header, &ecdsa_signature(&1, key, max(size, header_size), digest))

        for members <- [%{}, %{"alg" => alg}, %{"alg" => alg, "use" => nil}] do
          keys = [
            ec_jwk(Map.put_new(members, "alg", nil)),
            p384_jwk(members),
            p521_jwk(members)
          ]

          assert_invalid_jwt(keys, token)
          assert_invalid_jwt(keys, resized_token)
        end
      end
    end

    test "does not read a key from the jwk, jku, x5u and x5c members of the token header" do
      {_kty, other_jwk} = @other_key |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

      members = [
        %{"jwk" => other_jwk},
        %{"jwk" => Map.put(other_jwk, "kid", @kid)},
        %{"jku" => "https://keys.example.com/jwks"},
        %{"x5u" => "https://keys.example.com/certificate"},
        %{"x5c" => [Base.encode64(:crypto.strong_rand_bytes(64))]}
      ]

      sign = fn key, header ->
        {_jws, token} = key |> JOSE.JWT.sign(header, claims()) |> JOSE.JWS.compact()
        token
      end

      for member <- members do
        header = Map.merge(%{"alg" => "RS256", "kid" => @kid}, member)

        # The key that the header names signs the token.
        assert_invalid_jwt([rsa_jwk()], sign.(@other_key, header))

        # The key of the JWKS signs the token. The member has no effect.
        assert authenticate_token([rsa_jwk()], sign.(@signing_key, header)).authenticated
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

    test "rejects an ECDSA signature whose size does not fit the curve of the key" do
      k256_key = JOSE.JWK.generate_key({:ec, "secp256k1"})

      cases = [
        {@ec_key, "ES256", @ec_kid, 32},
        {@p384_key, "ES384", "key_p384", 48},
        {@p521_key, "ES512", "key_p521", 66},
        {k256_key, "ES256K", "key_k256", 32}
      ]

      # The keys with no alg member, then with the alg member.
      for {key, alg, kid, size} <- cases, members <- [%{}, %{"alg" => alg}] do
        keys = [jwk(key, Map.put(members, "kid", kid))]
        token = token(key, alg, kid)

        assert authenticate_token(keys, token).authenticated

        changes = [
          &binary_part(&1, 0, 2 * size - 1),
          &(&1 <> <<0>>),
          &(<<0>> <> &1),
          # R and S with one more zero byte each, then with two. The value is
          # the same.
          fn <<r::binary-size(^size), s::binary-size(^size)>> ->
            <<0, r::binary, 0, s::binary>>
          end,
          fn <<r::binary-size(^size), s::binary-size(^size)>> ->
            <<0, 0, r::binary, 0, 0, s::binary>>
          end,
          # The ASN.1 DER form of the same signature.
          fn <<r::unsigned-size(^size * 8), s::unsigned-size(^size * 8)>> ->
            :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
          end,
          &(&1 <> &1),
          fn _signature -> "" end
        ]

        for change <- changes do
          assert_invalid_jwt(keys, change_signature(token, change))
        end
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

    test "rejects a token whose algorithm differs from the alg member of a key with no use member" do
      for alg <- ["RS384", "PS256", "ES256", "rs256", "RS256 ", ""] do
        keys = [Map.delete(rsa_jwk(%{"alg" => alg}), "use"), ec_jwk()]

        assert_invalid_jwt(keys, rs256_token())
      end

      for alg <- ["ES384", "ES256K", "RS256", "es256", ""] do
        keys = [rsa_jwk(), Map.delete(ec_jwk(%{"alg" => alg}), "use")]

        assert_invalid_jwt(keys, es256_token())
      end

      # A use member that is not a signature use, with and without an alg member.
      for use <- ["enc", "SIG", "", 7, ["sig"]], members <- [%{}, %{"alg" => nil}] do
        assert_invalid_jwt([rsa_jwk(Map.put(members, "use", use)), ec_jwk()], rs256_token())
        assert_invalid_jwt([rsa_jwk(), ec_jwk(Map.put(members, "use", use))], es256_token())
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

      {:ok, okp_x} = Base.url_decode64(okp_jwk()["x"], padding: false)

      malformed_okp_keys = [
        Map.delete(okp_jwk(), "x"),
        Map.delete(okp_jwk(), "crv"),
        okp_jwk(%{"crv" => "Ed448"}),
        okp_jwk(%{"crv" => "X25519"}),
        okp_jwk(%{"crv" => "P-256"}),
        okp_jwk(%{"x" => 12}),
        okp_jwk(%{"x" => "!!!"}),
        okp_jwk(%{"x" => base64url(binary_part(okp_x, 0, 31))}),
        okp_jwk(%{"x" => base64url(<<0>> <> okp_x)}),
        okp_jwk(%{"x" => base64url(:crypto.strong_rand_bytes(32))}),
        okp_jwk(%{"kty" => "EC"}),
        okp_jwk(%{"kty" => "oct", "k" => okp_jwk()["x"]})
      ]

      for key <- malformed_okp_keys do
        assert_invalid_jwt([rsa_jwk(), key], token(@okp_key, "EdDSA", "key_okp"))
      end

      {:ok, p384_x} = Base.url_decode64(p384_jwk()["x"], padding: false)

      malformed_p384_keys = [
        p384_jwk(%{"crv" => "P-256"}),
        p384_jwk(%{"crv" => "P-521"}),
        p384_jwk(%{"x" => base64url(binary_part(p384_x, 0, 47))}),
        p384_jwk(%{"x" => base64url(<<0>> <> p384_x)}),
        p384_jwk(%{"x" => base64url(:crypto.strong_rand_bytes(48))})
      ]

      for key <- malformed_p384_keys do
        assert_invalid_jwt([rsa_jwk(), key], token(@p384_key, "ES384", "key_p384"))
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

    test "rejects a correctly signed token whose payload is not a JSON object" do
      keys = [rsa_jwk(), ec_jwk()]

      for payload <- ["not JSON", "", "7", "null", ~s("text"), "[1, 2]", ~s([{"sid": "s"}])],
          {key, alg, kid} <- [{@signing_key, "RS256", @kid}, {@ec_key, "ES256", @ec_kid}] do
        {_jws, token} =
          key |> JOSE.JWS.sign(payload, %{"alg" => alg, "kid" => kid}) |> JOSE.JWS.compact()

        assert_invalid_jwt(keys, token)
      end
    end

    test "rejects a token whose signature is not base64url" do
      keys = [rsa_jwk(), ec_jwk()]

      for token <- [rs256_token(), es256_token()] do
        [header, payload, signature] = String.split(token, ".")
        {head, tail} = String.split_at(signature, 10)

        for bad_signature <- ["!!!", "A", signature <> "=", signature <> "A", head <> " " <> tail] do
          assert_invalid_jwt(keys, header <> "." <> payload <> "." <> bad_signature)
        end
      end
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

    test "rejects an access token that has no exp claim" do
      token = claims() |> Map.delete("exp") |> jwt()
      {:ok, sealed} = WorkOS.Session.seal_session(%{access_token: token}, @cookie_password)

      result =
        nil |> WorkOS.Session.new(sealed, @cookie_password) |> WorkOS.Session.authenticate()

      refute result.authenticated
      refute result.needs_refresh
      assert result.reason == "invalid_jwt"
      assert result.session_id == nil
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
