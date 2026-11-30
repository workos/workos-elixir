# @oagen-ignore-file — hand-maintained; client-side session-cookie management.

defmodule WorkOS.Session do
  @moduledoc """
  Sealed session-cookie management for AuthKit.

  A sealed session is an encrypted (AES-256-GCM) cookie value holding the
  access token, refresh token, and user returned by an authentication flow.

      session = WorkOS.Session.new(client, sealed_cookie, cookie_password)

      result = WorkOS.Session.authenticate(session)
      result.authenticated
      #=> true

      {:ok, refreshed} = WorkOS.Session.refresh(session)
      refreshed.sealed_session

  With a client, `authenticate/1` verifies the access token's signature
  against the client's JWKS and checks that it is a user access token.

  Convenience entry points that skip building the struct:

    * `authenticate/2` — deprecated; one-shot authentication without a client
    * `refresh_session/4` — one-shot refresh from a sealed value
    * `seal_session_from_auth_response/2` — seal an `WorkOS.AuthenticateResponse`
    * `seal_data/2` / `unseal_data/2` — raw seal/unseal for arbitrary data

  The cookie password should be a hex-encoded 32-byte key (64 hex characters);
  any other non-empty value is hashed with SHA-256 to derive the key.
  """

  @default_base_url "https://api.workos.com"
  @nonce_size 12
  @tag_size 16
  @jwks_cache_ttl_s 300
  @jwks_refetch_interval_s 30

  # The only JWS algorithms that `authenticate/1` accepts, and the one JWK type
  # that verifies each of them. The table is fixed: the token, the JWKS and the
  # caller cannot change it.
  @jwt_algorithms %{
    "RS256" => %{"kty" => "RSA"},
    "ES256" => %{"kty" => "EC", "crv" => "P-256"}
  }
  # In a JWS, an ES256 signature is R || S, each 32 bytes (RFC 7518, section 3.4).
  @es256_signature_size 64
  @p256_coordinate_size 32

  defstruct [:client, :sealed_session, :cookie_password]

  @type t :: %__MODULE__{
          client: WorkOS.Client.t() | nil,
          sealed_session: String.t() | nil,
          cookie_password: String.t()
        }

  @typedoc "Session payload carried inside the sealed cookie."
  @type session_data :: %{
          access_token: String.t() | nil,
          refresh_token: String.t() | nil,
          user: WorkOS.User.t() | map() | nil,
          impersonator: WorkOS.AuthenticateResponseImpersonator.t() | map() | nil
        }

  @typedoc """
  Result of `authenticate/1`. When `authenticated` is `false`, `reason` is one
  of `"no_session_cookie_provided"`, `"invalid_session_cookie"`,
  `"invalid_jwt"`, or `"session_expired"`. `needs_refresh` is `true` when the
  cookie was valid but the access token has expired — refresh the session
  before treating the user as unauthenticated.
  """
  @type auth_result :: %{
          authenticated: boolean(),
          session_id: String.t() | nil,
          organization_id: String.t() | nil,
          role: String.t() | nil,
          permissions: [String.t()] | nil,
          entitlements: [String.t()] | nil,
          user: WorkOS.User.t() | map() | nil,
          impersonator: WorkOS.AuthenticateResponseImpersonator.t() | map() | nil,
          needs_refresh: boolean(),
          reason: String.t() | nil
        }

  @typedoc "Successful result of `refresh/2`."
  @type refresh_result :: %{
          authenticated: true,
          sealed_session: String.t(),
          session: session_data()
        }

  @typedoc """
  Failed result of `refresh/2`. `reason` is one of
  `"no_session_cookie_provided"`, `"invalid_session_cookie"`,
  `"no_refresh_token"`, `"refresh_token_revoked"`, or `"refresh_failed"`;
  `error` carries the underlying API error when the refresh call itself failed.
  """
  @type refresh_error :: %{
          authenticated: false,
          reason: String.t(),
          error: WorkOS.Error.error() | nil
        }

  @doc """
  Builds a session helper from a sealed cookie value.

  `client` is required by `refresh/2` and for `authenticate/1` to verify the
  access token. Passing `nil` is deprecated: `authenticate/1` then reads the
  access token's claims without verifying its signature.
  """
  @spec new(WorkOS.Client.t() | nil, String.t() | nil, String.t()) :: t()
  def new(client, sealed_session, cookie_password) do
    %__MODULE__{client: client, sealed_session: sealed_session, cookie_password: cookie_password}
  end

  @doc """
  Validates the sealed session: unseals the cookie, checks the access token,
  and extracts its JWT claims. See `t:auth_result/0`.

  When the session has a client, the access token's RS256 or ES256 signature
  is verified against the client's JWKS (fetched from `WorkOS.JWKS.url/1` and
  cached), and the token must be a user access token. When the client sets
  `:jwt_issuer`, the token's `iss` claim must match one of the accepted
  issuers. Tokens that fail any check return reason `"invalid_jwt"`. Raises if the JWKS cannot be fetched.

  The SDK accepts only the RS256 and ES256 signature algorithms. It verifies an
  RS256 token only with an RSA key, and an ES256 token only with an EC key on
  the P-256 curve. The `kid` of the token selects the key. The SDK ignores all
  other keys in the JWKS. This includes keys of a type that the SDK does not
  know.

  Without a client (deprecated), the claims are read without verifying the
  signature.
  """
  @spec authenticate(t()) :: auth_result()
  def authenticate(%__MODULE__{sealed_session: sealed}) when sealed in [nil, ""] do
    failed_auth("no_session_cookie_provided")
  end

  def authenticate(%__MODULE__{} = session) do
    with {:ok, data} <- unseal_session(session.sealed_session, session.cookie_password),
         {:ok, claims} <- claims_for(session.client, data) do
      base = %{
        session_id: claims["sid"],
        organization_id: claims["org_id"],
        role: claims["role"],
        permissions: claims["permissions"],
        entitlements: claims["entitlements"],
        user: data.user,
        impersonator: data.impersonator
      }

      if expired?(claims) do
        Map.merge(failed_auth("session_expired"), Map.put(base, :needs_refresh, true))
      else
        Map.merge(failed_auth(nil), Map.put(base, :authenticated, true))
      end
    else
      {:error, :invalid_jwt} -> failed_auth("invalid_jwt")
      {:error, _reason} -> failed_auth("invalid_session_cookie")
    end
  end

  @doc """
  One-shot session authentication from a sealed value and cookie password.

  Deprecated: this does not verify the access token's signature. Use
  `new/3` with a client, then `authenticate/1`.
  """
  @deprecated "Use WorkOS.Session.new/3 with a client, then WorkOS.Session.authenticate/1"
  @spec authenticate(String.t() | nil, String.t()) :: auth_result()
  def authenticate(sealed_session, cookie_password) do
    nil |> new(sealed_session, cookie_password) |> authenticate()
  end

  @doc """
  Refreshes the session using its refresh token and reseals it.

  Returns `{:ok, refresh_result}` with the new sealed session, or
  `{:error, refresh_error}` — see `t:refresh_error/0` for the reasons.
  """
  @spec refresh(t(), keyword()) :: {:ok, refresh_result()} | {:error, refresh_error()}
  def refresh(session, opts \\ [])

  def refresh(%__MODULE__{sealed_session: sealed}, _opts) when sealed in [nil, ""] do
    {:error, failed_refresh("no_session_cookie_provided")}
  end

  def refresh(%__MODULE__{client: nil}, _opts) do
    raise ArgumentError, "a WorkOS.Client is required for session refresh"
  end

  def refresh(%__MODULE__{} = session, opts) do
    case unseal_session(session.sealed_session, session.cookie_password) do
      {:error, _reason} ->
        {:error, failed_refresh("invalid_session_cookie")}

      {:ok, %{refresh_token: refresh_token}} when refresh_token in [nil, ""] ->
        {:error, failed_refresh("no_refresh_token")}

      {:ok, data} ->
        do_refresh(session, data, opts)
    end
  end

  @doc """
  One-shot session refresh from a sealed value and cookie password.
  """
  @spec refresh_session(WorkOS.Client.t(), String.t() | nil, String.t(), keyword()) ::
          {:ok, refresh_result()} | {:error, refresh_error()}
  def refresh_session(client, sealed_session, cookie_password, opts \\ []) do
    client |> new(sealed_session, cookie_password) |> refresh(opts)
  end

  @doc """
  Builds the logout URL for the session.

  The session ID is read from the access token's claims — an expired access
  token still yields a usable logout URL. Options:

    * `:return_to` — URL to redirect to after logout
  """
  @spec get_logout_url(t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def get_logout_url(%__MODULE__{} = session, opts \\ []) do
    case authenticate(session) do
      %{session_id: session_id} when is_binary(session_id) and session_id != "" ->
        base_url = if session.client, do: session.client.base_url, else: @default_base_url

        query =
          %{"session_id" => session_id}
          |> maybe_put("return_to", opts[:return_to])
          |> URI.encode_query()

        {:ok, "#{base_url}/user_management/sessions/logout?#{query}"}

      %{reason: reason} ->
        {:error, reason || "session has no session ID"}
    end
  end

  @doc """
  Seals session data (or any auth artifact) from a `WorkOS.AuthenticateResponse`,
  producing a sealed cookie value directly from a successful auth exchange.
  """
  @spec seal_session_from_auth_response(WorkOS.AuthenticateResponse.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def seal_session_from_auth_response(%WorkOS.AuthenticateResponse{} = response, cookie_password) do
    seal_session(
      %{
        access_token: response.access_token,
        refresh_token: response.refresh_token,
        user: response.user,
        impersonator: response.impersonator
      },
      cookie_password
    )
  end

  @doc """
  Seals a `t:session_data/0` map into a cookie value.
  """
  @spec seal_session(session_data(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def seal_session(data, cookie_password) do
    %{
      "access_token" => data[:access_token],
      "refresh_token" => data[:refresh_token],
      "user" => dump(data[:user]),
      "impersonator" => dump(data[:impersonator])
    }
    |> WorkOS.Cast.drop_nils()
    |> seal_data(cookie_password)
  end

  @doc """
  Seals any JSON-serializable term with AES-256-GCM under the given password.
  Returns a base64-encoded string (`nonce || ciphertext || tag`).
  """
  @spec seal_data(term(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def seal_data(data, password) do
    with {:ok, key} <- derive_key(password) do
      plaintext = JSON.encode!(data)
      nonce = :crypto.strong_rand_bytes(@nonce_size)

      {ciphertext, tag} =
        :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, plaintext, "", true)

      {:ok, Base.encode64(nonce <> ciphertext <> tag)}
    end
  end

  @doc """
  Unseals a value produced by `seal_data/2` back into the original term.
  """
  @spec unseal_data(String.t(), String.t()) :: {:ok, term()} | {:error, term()}
  def unseal_data(sealed, password) do
    with {:ok, key} <- derive_key(password),
         {:ok, raw} <- decode_sealed(sealed),
         {:ok, plaintext} <- decrypt(raw, key) do
      case JSON.decode(plaintext) do
        {:ok, decoded} -> {:ok, decoded}
        {:error, _} -> {:error, :invalid_payload}
      end
    end
  end

  defp dump(%WorkOS.User{} = user), do: WorkOS.User.to_map(user)

  defp dump(%WorkOS.AuthenticateResponseImpersonator{} = impersonator),
    do: WorkOS.AuthenticateResponseImpersonator.to_map(impersonator)

  defp dump(other), do: other

  defp decode_sealed(sealed) when is_binary(sealed) do
    case Base.decode64(sealed) do
      {:ok, raw} when byte_size(raw) >= @nonce_size + @tag_size -> {:ok, raw}
      {:ok, _short} -> {:error, :sealed_data_too_short}
      :error -> {:error, :invalid_base64}
    end
  end

  defp decode_sealed(_sealed), do: {:error, :invalid_base64}

  defp decrypt(raw, key) do
    ciphertext_size = byte_size(raw) - @nonce_size - @tag_size

    <<nonce::binary-size(@nonce_size), ciphertext::binary-size(^ciphertext_size),
      tag::binary-size(@tag_size)>> = raw

    case :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, ciphertext, "", tag, false) do
      plaintext when is_binary(plaintext) -> {:ok, plaintext}
      :error -> {:error, :decryption_failed}
    end
  end

  # The password is either a hex-encoded 32-byte key used verbatim, or any
  # other non-empty string hashed with SHA-256. Empty passwords are rejected:
  # SHA-256("") is publicly known, so accepting one would let anyone forge
  # and unseal session cookies.
  defp derive_key(password) when is_binary(password) do
    case Base.decode16(password, case: :mixed) do
      {:ok, <<key::binary-size(32)>>} -> {:ok, key}
      _ when password == "" -> {:error, :empty_cookie_password}
      _ -> {:ok, :crypto.hash(:sha256, password)}
    end
  end

  defp derive_key(_password), do: {:error, :empty_cookie_password}

  defp unseal_session(sealed, password) do
    case unseal_data(sealed, password) do
      {:ok, data} when is_map(data) ->
        {:ok,
         %{
           access_token: data["access_token"],
           refresh_token: data["refresh_token"],
           user: WorkOS.Cast.nested(data["user"], &WorkOS.User.from_map/1),
           impersonator:
             WorkOS.Cast.nested(
               data["impersonator"],
               &WorkOS.AuthenticateResponseImpersonator.from_map/1
             )
         }}

      {:ok, _other} ->
        {:error, :invalid_payload}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp claims_for(_client, %{access_token: token}) when token in [nil, ""],
    do: {:error, :invalid_jwt}

  defp claims_for(nil, %{access_token: token}), do: decode_jwt_claims(token)

  defp claims_for(client, %{access_token: token}) do
    with {:ok, alg, kid} <- token_header(token),
         {:ok, jwk} <- signing_key(client, kid, alg),
         {:ok, claims} <- verify_signature(jwk, alg, token) do
      if user_access_token?(claims) and accepted_issuer?(client, claims),
        do: {:ok, claims},
        else: {:error, :invalid_jwt}
    end
  end

  defp accepted_issuer?(%WorkOS.Client{jwt_issuer: nil}, _claims), do: true
  defp accepted_issuer?(%WorkOS.Client{jwt_issuer: issuers}, claims), do: claims["iss"] in issuers

  # Reads the algorithm and the key ID from the protected header. The algorithm
  # must be an exact match of a name in @jwt_algorithms. A `crit` member names
  # extensions that the verifier must understand (RFC 7515, section 4.1.11).
  # The SDK understands no extension. Thus it rejects each token that has a
  # `crit` member.
  defp token_header(token) do
    with {:ok, header} <- JSON.decode(JOSE.JWS.peek_protected(token)),
         %{"alg" => alg, "kid" => kid}
         when is_map_key(@jwt_algorithms, alg) and is_binary(kid) <- header,
         false <- is_map_key(header, "crit") do
      {:ok, alg, kid}
    else
      _ -> {:error, :invalid_jwt}
    end
  rescue
    _ -> {:error, :invalid_jwt}
  end

  # `alg` is the algorithm in the token header. `signing_key/3` gives only a key
  # that is bound to this algorithm.
  defp verify_signature(jwk, alg, token) do
    with true <- signature_size?(alg, token),
         {true, %JOSE.JWT{fields: claims}, _jws} <- JOSE.JWT.verify_strict(jwk, [alg], token) do
      {:ok, claims}
    else
      _ -> {:error, :invalid_jwt}
    end
  rescue
    _ -> {:error, :invalid_jwt}
  end

  # An ES256 signature of another length is not valid. The SDK makes this check
  # itself. Thus the check does not depend on the jose release.
  defp signature_size?("ES256", token),
    do: byte_size(JOSE.JWS.peek_signature(token)) == @es256_signature_size

  defp signature_size?(_alg, _token), do: true

  # Other token types signed by the same environment key (agent and widget
  # tokens) carry `sub_profile` or `sub_type`, or lack `sid`/`auth_time`.
  defp user_access_token?(claims) do
    is_binary(claims["sid"]) and is_number(claims["auth_time"]) and
      claims["sub_profile"] in [nil, "user"] and is_nil(claims["sub_type"])
  end

  # JWKS are cached per URL. A missing or unknown `kid` triggers a refetch (to
  # pick up rotated keys), at most once per @jwks_refetch_interval_s; a failed
  # fetch is re-raised until then. Fetches for a URL are serialized so
  # concurrent callers share one request.
  defp signing_key(client, kid, alg) do
    url = WorkOS.JWKS.url(client)

    result =
      case cached_signing_keys(url, kid) do
        :miss ->
          :global.trans(
            {{__MODULE__, :jwks, url}, self()},
            fn -> fetch_unless_cached(client, url, kid) end,
            [node()]
          )

        result ->
          result
      end

    # The `kid` selects the keys. A key verifies only the algorithm that its
    # type is bound to. Thus a key of another type is not a match.
    case result do
      {:ok, %{^alg => jwk}} -> {:ok, jwk}
      _ -> {:error, :invalid_jwt}
    end
  end

  defp fetch_unless_cached(client, url, kid) do
    case cached_signing_keys(url, kid) do
      :miss -> fetch_signing_keys(client, url, kid)
      result -> result
    end
  end

  defp cached_signing_keys(url, kid) do
    now = System.monotonic_time(:second)
    cache = :persistent_term.get({__MODULE__, :jwks, url}, nil)

    case cache do
      %{fetched_at: fetched_at, keys: %{^kid => by_alg}}
      when now - fetched_at < @jwks_cache_ttl_s ->
        {:ok, by_alg}

      %{attempted_at: attempted_at, error: error}
      when now - attempted_at < @jwks_refetch_interval_s ->
        if error, do: raise(error), else: {:error, :invalid_jwt}

      _ ->
        :miss
    end
  end

  defp fetch_signing_keys(client, url, kid) do
    cache_key = {__MODULE__, :jwks, url}
    now = System.monotonic_time(:second)

    # The verifier reads the raw JWKS document. The `WorkOS.JwksResponse` model
    # holds RSA members only. Thus it cannot hold a key of another type.
    case WorkOS.Client.request(client, :get, String.replace_prefix(url, client.base_url, "")) do
      {:ok, body} ->
        keys = usable_keys(body)

        :persistent_term.put(cache_key, %{
          fetched_at: now,
          keys: keys,
          attempted_at: now,
          error: nil
        })

        case keys do
          %{^kid => by_alg} -> {:ok, by_alg}
          _ -> {:error, :invalid_jwt}
        end

      {:error, error} ->
        cache = :persistent_term.get(cache_key, %{fetched_at: now, keys: %{}})
        :persistent_term.put(cache_key, Map.merge(cache, %{attempted_at: now, error: error}))
        raise error
    end
  end

  # Builds `%{kid => %{algorithm => jwk}}` from a raw JWKS document. The
  # verifier skips a key that it cannot use. Such a key is never an error. Two
  # keys can share a `kid` when their types are different (RFC 7517, section
  # 4.5). If two keys have the same `kid` and type, the verifier keeps the first
  # one.
  defp usable_keys(%{"keys" => keys}) when is_list(keys) do
    Enum.reduce(keys, %{}, fn key, acc ->
      case usable_key(key) do
        {kid, alg, jwk} -> Map.update(acc, kid, %{alg => jwk}, &Map.put_new(&1, alg, jwk))
        nil -> acc
      end
    end)
  end

  defp usable_keys(_body), do: %{}

  # Reads one raw JWK. Returns `{kid, algorithm, jwk}`, or nil for a key that
  # the verifier does not use: an unknown key type or curve, a key that is not
  # for signatures, a key for another algorithm, or a malformed key. The `use`
  # and `alg` members are optional.
  defp usable_key(%{"kid" => kid} = key) when is_binary(kid) do
    with {alg, _type} <- Enum.find(@jwt_algorithms, &key_type?(key, &1)),
         true <- key["use"] in [nil, "sig"],
         true <- key["alg"] in [nil, alg],
         %{} = public_key <- public_key(key) do
      {kid, alg, JOSE.JWK.from_map(public_key)}
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp usable_key(_key), do: nil

  defp key_type?(key, {_alg, type}), do: Map.take(key, Map.keys(type)) == type

  # Returns the public members that the verifier reads, or nil if one of them
  # is malformed. The verifier ignores all other members (`x5c`, for example).
  defp public_key(%{"kty" => "RSA", "n" => n, "e" => e}) do
    if base64url_size(n) > 0 and base64url_size(e) > 0,
      do: %{"kty" => "RSA", "n" => n, "e" => e}
  end

  defp public_key(%{"kty" => "EC", "crv" => "P-256", "x" => x, "y" => y}) do
    if base64url_size(x) == @p256_coordinate_size and base64url_size(y) == @p256_coordinate_size,
      do: %{"kty" => "EC", "crv" => "P-256", "x" => x, "y" => y}
  end

  defp public_key(_key), do: nil

  defp base64url_size(value) when is_binary(value) do
    case Base.url_decode64(value, padding: false) do
      {:ok, decoded} -> byte_size(decoded)
      :error -> 0
    end
  end

  defp base64url_size(_value), do: 0

  # Decodes the payload of a JWT without verifying its signature.
  defp decode_jwt_claims(token) do
    with [_header, payload, _signature] <- String.split(token, "."),
         {:ok, decoded} <- Base.url_decode64(payload, padding: false),
         {:ok, claims} when is_map(claims) <- JSON.decode(decoded) do
      {:ok, claims}
    else
      _ -> {:error, :invalid_jwt}
    end
  end

  defp expired?(%{"exp" => exp}) when is_integer(exp),
    do: System.system_time(:second) >= exp

  defp expired?(_claims), do: false

  defp do_refresh(session, data, opts) do
    params =
      %{"refresh_token" => data.refresh_token}
      |> maybe_put("organization_id", organization_id_from(data))

    case WorkOS.UserManagement.authenticate_with_refresh_token(session.client, params, opts) do
      {:ok, response} ->
        new_data = %{
          access_token: response.access_token,
          refresh_token: response.refresh_token,
          user: response.user,
          impersonator: response.impersonator
        }

        with {:ok, sealed} <- seal_session(new_data, session.cookie_password) do
          {:ok, %{authenticated: true, sealed_session: sealed, session: new_data}}
        end

      {:error, %WorkOS.ApiError{status: 401, code: "invalid_grant"} = error} ->
        {:error, failed_refresh("refresh_token_revoked", error)}

      {:error, error} ->
        {:error, failed_refresh("refresh_failed", error)}
    end
  end

  defp organization_id_from(%{access_token: token}) when is_binary(token) and token != "" do
    case decode_jwt_claims(token) do
      {:ok, %{"org_id" => org_id}} when is_binary(org_id) and org_id != "" -> org_id
      _ -> nil
    end
  end

  defp organization_id_from(_data), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp failed_auth(reason) do
    %{
      authenticated: false,
      session_id: nil,
      organization_id: nil,
      role: nil,
      permissions: nil,
      entitlements: nil,
      user: nil,
      impersonator: nil,
      needs_refresh: false,
      reason: reason
    }
  end

  defp failed_refresh(reason, error \\ nil) do
    %{authenticated: false, reason: reason, error: error}
  end
end
