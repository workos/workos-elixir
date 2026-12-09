# WorkOS Elixir SDK v4 Migration Guide

This guide lists the breaking changes between version 3.1.0 and version 4.0.0 of the WorkOS Elixir SDK. For each change, it shows how to update your code.

## At a Glance

- `WorkOS.Session.authenticate/1` now verifies the signature of the access token. For this, it gets the JWKS of your client.
- Version 4.0.0 removes `WorkOS.PipesProvider`. Its two functions are now in `WorkOS.Pipes`.
- Two functions have a new `params` argument before `opts`.
- Eight enum modules do not have the value `:discord_oauth`.
- One model has a new name.
- Five functions are deprecated.

Version 4.0.0 gives no function and no struct field a new name. Thus most of your calls do not change.

## How to Upgrade

1. Change the dependency in `mix.exs`.

   ```elixir
   def deps do
     [{:workos, "~> 4.0"}]
   end
   ```

2. Get the new version.

   ```sh
   mix deps.update workos
   ```

3. Compile your application with warnings as errors.

   ```sh
   mix compile --force --warnings-as-errors
   ```

4. Correct each message. The table below shows the applicable section for each one.
5. Find each call of the two functions in section 2 and section 3. The compiler gives no message for these calls.
6. Find each use of the atom `:discord_oauth`. The compiler gives no message for it. See section 4.
7. Read section 1 if your application uses `WorkOS.Session`.
8. Run your tests.

The Elixir compiler gives a warning, and not an error, for a module or a function that does not exist. Thus step 3 uses `--warnings-as-errors`.

| Compiler message | Section |
| --- | --- |
| `WorkOS.Session.authenticate/2 is deprecated` | 1 |
| `WorkOS.PipesProvider.… is undefined (module WorkOS.PipesProvider is not available or is yet to be defined)` | 2 |
| `struct WorkOS.DataIntegrationCredentialsResponseCredential is undefined` | 5 |
| `WorkOS.DirectorySync.get_group/2 is deprecated` | 6 |

## 1. Session Verification

In 3.1.0, `WorkOS.Session.authenticate/1` reads the claims of the access token. It does not verify the signature of the token.

In 4.0.0, `authenticate/1` verifies the signature when the session has a client. It gets the JWKS of the client from `/sso/jwks/<client_id>` and verifies the token with a key from that JWKS.

### What changes for your application

- The client of the session must have a `client_id`. Without one, `authenticate/1` raises `ArgumentError`.
- The first call sends one request for the JWKS. The SDK keeps the JWKS in a cache for 300 seconds.
- If the JWKS request fails, `authenticate/1` raises `WorkOS.ApiError` or `WorkOS.TransportError`. It does not return `authenticated: false`.
- `WorkOS.Session.get_logout_url/2` calls `authenticate/1`. Thus it has the same checks, and it returns `{:error, "invalid_jwt"}` for a token that fails one.
- The SDK has a new dependency, `jose`. `mix deps.update workos` gets it.

### Tokens that 4.0.0 rejects

For each of these tokens, 3.1.0 returns `authenticated: true`. Version 4.0.0 returns `authenticated: false` with the reason `"invalid_jwt"`.

- A token with a signature that is not correct.
- A token with a `kid` that the JWKS does not have.
- A token that is not a user access token, for example an agent token or a widget token.
- A token with no `exp` claim, or with an `exp` claim that is not a number.
- A token with a `crit` header.

The SDK has no list of permitted algorithms. It accepts each algorithm that the key in the JWKS can verify.

### The `:jwt_issuer` option

`WorkOS.Client.new/1` has a new option, `:jwt_issuer`. Its value is a string or a list of strings. If you do not set it, the SDK reads the environment variable `WORKOS_ISSUER`.

When the client has an issuer, the `iss` claim of the token must be one of the accepted values. When the client has no issuer, the SDK does not examine `iss`.

### `authenticate/2` is deprecated

`WorkOS.Session.authenticate/2` has no client. Thus it cannot verify the signature, and it works as it did in 3.1.0. The compiler gives a warning for each call. Use `new/3` with a client, and then `authenticate/1`.

#### Before

```elixir
result = WorkOS.Session.authenticate(sealed_session, cookie_password)
```

#### After

```elixir
client = WorkOS.client(api_key: api_key, client_id: client_id)

result =
  client
  |> WorkOS.Session.new(sealed_session, cookie_password)
  |> WorkOS.Session.authenticate()
```

### A JWKS request that fails

Do not sign the user out when the SDK cannot get the JWKS. The session can be valid.

```elixir
try do
  WorkOS.Session.authenticate(session)
rescue
  error in [WorkOS.ApiError, WorkOS.TransportError] ->
    # The SDK did not get the JWKS. Do not sign the user out.
    {:error, error}
end
```

## 2. Pipes Provider Functions

Version 4.0.0 removes the module `WorkOS.PipesProvider`. `WorkOS.Pipes` now has its two functions.

| Function in 3.1.0 | Function in 4.0.0 |
| --- | --- |
| `WorkOS.PipesProvider.list_organization_data_integration_configurations(client, organization_id, opts)` | `WorkOS.Pipes.list_organization_data_integration_configurations(client, organization_id, params, opts)` |
| `WorkOS.PipesProvider.update_organization_data_integration_configuration(client, organization_id, slug, params, opts)` | `WorkOS.Pipes.update_organization_data_integration_configuration(client, organization_id, slug, params, opts)` |

The list function has a new `params` argument before `opts`. If your call has `opts`, put `%{}` before it.

If you do not make this change, the SDK sends your options as query parameters. The compiler gives no message.

### Before

```elixir
WorkOS.PipesProvider.list_organization_data_integration_configurations(
  client,
  organization_id,
  timeout: 5_000
)
```

### After

```elixir
WorkOS.Pipes.list_organization_data_integration_configurations(
  client,
  organization_id,
  %{},
  timeout: 5_000
)
```

## 3. `send_verification_email`

`WorkOS.UserManagement.send_verification_email` has a new `params` argument before `opts`.

| Signature in 3.1.0 | Signature in 4.0.0 |
| --- | --- |
| `send_verification_email(client, id, opts \\ [])` | `send_verification_email(client, id, params \\ %{}, opts \\ [])` |

A call with two arguments does not change. If your call has `opts`, put `%{}` before it.

If you do not make this change, the SDK sends your options as the request body. The compiler gives no message.

### Before

```elixir
WorkOS.UserManagement.send_verification_email(client, user_id, timeout: 5_000)
```

### After

```elixir
WorkOS.UserManagement.send_verification_email(client, user_id, %{}, timeout: 5_000)
```

## 4. The `:discord_oauth` Enum Value

These eight enum modules do not have the value `:discord_oauth` in 4.0.0:

- `WorkOS.AuthenticateResponseAuthenticationMethod`
- `WorkOS.ConnectionActivatedDataConnectionType`
- `WorkOS.ConnectionDeactivatedDataConnectionType`
- `WorkOS.ConnectionDeletedDataConnectionType`
- `WorkOS.ConnectionsConnectionType`
- `WorkOS.ConnectionType`
- `WorkOS.ProfileConnectionType`
- `WorkOS.UserIdentitiesGetItemProvider`

`cast/1` of each module keeps a value that it does not know as a string. Thus a field that has the wire value `"DiscordOAuth"` is now the string `"DiscordOAuth"`, and not the atom `:discord_oauth`.

These struct fields use the eight modules: `connection_type` of `WorkOS.Connection`, `WorkOS.Profile` and the three connection event data structs, `authentication_method` of `WorkOS.AuthenticateResponse` and `WorkOS.ActionContext`, and `provider` of `WorkOS.UserIdentitiesGetItem`.

### Before

```elixir
def discord?(%WorkOS.Connection{connection_type: :discord_oauth}), do: true
def discord?(%WorkOS.Connection{}), do: false
```

### After

```elixir
def discord?(%WorkOS.Connection{connection_type: "DiscordOAuth"}), do: true
def discord?(%WorkOS.Connection{}), do: false
```

## 5. Models

### `WorkOS.DataIntegrationCredentialsResponseCredential` has a new name

| Name in 3.1.0 | Name in 4.0.0 |
| --- | --- |
| `WorkOS.DataIntegrationCredentialsResponseCredential` | `WorkOS.DataIntegrationVendedCredential` |

This struct is the `credential` field of `WorkOS.DataIntegrationCredentialsResponse`. The new struct has the six fields of the old struct, and the new fields `metadata` and `config`.

The `auth_method` field is now an atom of `WorkOS.DataIntegrationVendedCredentialAuthMethod`: `:oauth`, `:api_key` or `:client_credentials`. In 3.1.0, it is a string.

#### Before

```elixir
case response.credential do
  %WorkOS.DataIntegrationCredentialsResponseCredential{auth_method: "oauth", value: value} ->
    {:oauth, value}

  _other ->
    :none
end
```

#### After

```elixir
case response.credential do
  %WorkOS.DataIntegrationVendedCredential{auth_method: :oauth, value: value} ->
    {:oauth, value}

  _other ->
    :none
end
```

### `WorkOS.TokenQuery.grant_type` is an atom

The `grant_type` field of `WorkOS.TokenQuery` is now an atom of `WorkOS.TokenQueryGrantType`, for example `:authorization_code`. In 3.1.0, it is a string.

## 6. Deprecated Directory Sync Functions

Four functions of `WorkOS.DirectorySync` are deprecated. They work as they did in 3.1.0, but the compiler gives a warning for each call. Each one has a new function that takes the directory as an argument.

| Deprecated function | New function |
| --- | --- |
| `list_groups(client, params, opts)` | `list_groups_for_directory(client, directory_id, params, opts)` |
| `get_group(client, id, opts)` | `get_group_for_directory(client, directory_id, group_id, opts)` |
| `list_users(client, params, opts)` | `list_users_for_directory(client, directory_id, params, opts)` |
| `get_user(client, id, opts)` | `get_user_for_directory(client, directory_id, user_id, opts)` |

The two new user functions return `WorkOS.DirectoryUser` structs. The two deprecated user functions return `WorkOS.DirectoryUserWithGroups` structs.

### Before

```elixir
{:ok, page} = WorkOS.DirectorySync.list_groups(client, %{directory: directory_id})
{:ok, group} = WorkOS.DirectorySync.get_group(client, group_id)
```

### After

```elixir
{:ok, page} = WorkOS.DirectorySync.list_groups_for_directory(client, directory_id)
{:ok, group} = WorkOS.DirectorySync.get_group_for_directory(client, directory_id, group_id)
```

## 7. Parameter Names in the Documentation

The SDK sends each key of `params` as it is. This does not change in 4.0.0. The documentation of 3.1.0 gave two incorrect keys, and 4.0.0 corrects them.

| Key in the 3.1.0 documentation | Correct key | Functions |
| --- | --- | --- |
| `:after_` | `:after` | Each list function |
| `:updated_after` | `:updatedAfter` | `WorkOS.Vault.list_kv` |

If your code has one of the incorrect keys, the SDK sends that key as it is, in 3.1.0 and in 4.0.0. The API has no parameter with that name. Change the key to the correct one.

## 8. Types That Can Be `nil`

The typespec of each of these fields now includes `nil`. The values that the SDK gives do not change. Dialyzer can report new messages for code that uses these fields.

| Struct | Fields |
| --- | --- |
| `WorkOS.AuditLogEvent` | `occurred_at` |
| `WorkOS.ClaimViewResponse` | `user_code` |
| `WorkOS.Client` | `api_key` |
| `WorkOS.CustomProviderDefinition` | `authorization_url`, `token_url` |
| `WorkOS.DataIntegration` | `credentials` |
| `WorkOS.DataIntegrationInstallation` | `user_id` |
| `WorkOS.RadarSmsChallengeCodeSessionAuthenticateRequest` | `phone_number`, `verification_id` |
| `WorkOS.TokenQuery` | `code` |
| `WorkOS.UpdateAuditLogsRetention` | `retention_period_in_days` |
| `WorkOS.WebhookEndpoint` | `secret` |

## 9. Items That Do Not Change

- The SDK needs Elixir 1.18 or later.
- A client that you build with `:api_key` works as before.
- The `:credentials` option of `WorkOS.Client.new/1` is new and optional. It is for workload identity, and the README shows how to use it.
- The type `WorkOS.Error.error()` now includes `WorkOS.WorkloadIdentityError`. Only a client with `:credentials` returns this error.
- The names, the arguments and the return types of the `WorkOS.Session` functions do not change.
