# @oagen-ignore-file

defmodule WorkOS.WorkloadIdentity do
  @moduledoc """
  Workload identity federation: authenticate to WorkOS with the identity your
  platform already gives the workload, instead of a stored API key.

  An identity token provider returns the workload's JWT. The SDK exchanges it
  for a short-lived WorkOS access token, caches the token, and refreshes it
  before it expires. See `WorkOS.WorkloadIdentity.Credentials` to set it up.

  The exchange endpoint (`:token_url`) defaults to the WorkOS token endpoint,
  `https://signin.workos.com/oauth2/token`. A URL that you set must be an
  `https` URL: the request carries the identity token and the response
  carries the access token.

  ## Identity token providers

  A provider is a function, or a `{module, function, args}` tuple, that
  returns `{:ok, token}` or `{:error, reason}`. It is called again for every
  exchange attempt, so it needs no cache and no retries of its own.

  WorkOS accepts an identity token only when its audience is the audience of
  the client, `urn:workos:client:<client_id>`. WorkOS sets that audience from
  the client ID, and the credentials do the same. A function that takes one
  argument gets the audience on every call, so it can request a token for
  it. A zero-arity function and a `{module, function, args}` tuple are called
  as they are written.

  The `reason` a provider returns ends up in the
  `WorkOS.WorkloadIdentityError`: as its `:reason`, and in its message when
  it is a string, an atom or an exception. So a provider never puts the token
  in it. An exception a provider raises is reported by its module name only,
  because the message of an exception such as `MatchError` prints the value
  that failed to match, and that value can be the response that holds the
  token.

  This module has the two providers that read a token another process has
  already written somewhere: `token_file/1` and `token_env/1`. That process
  must request the token for the audience of the client, which `audience/1`
  returns. Any function of one of the two shapes works as a custom provider:

      provider = fn audience -> MyApp.Vault.fetch_jwt(audience) end
      provider = fn -> MyApp.Vault.fetch_jwt() end

  Providers for GitHub Actions, Google Cloud and AWS are separate packages:
  `workos_workload_identity_github_actions`, `workos_workload_identity_gcp`
  and `workos_workload_identity_aws`. Each takes the audience as its argument,
  so you do not set it.
  """

  @typedoc """
  Returns the workload's identity token. A function that takes one argument
  gets the audience of the client, `urn:workos:client:<client_id>`.
  """
  @type identity_token_provider ::
          (-> {:ok, String.t()} | {:error, term()})
          | (audience :: String.t() -> {:ok, String.t()} | {:error, term()})
          | {module(), atom(), [term()]}

  # WorkOS sets the audience of a client to this prefix and the client ID.
  # The token endpoint accepts an identity token for that audience only.
  @audience_prefix "urn:workos:client:"

  @doc """
  Returns the audience of a client: `urn:workos:client:<client_id>`.

  WorkOS sets this value from the client ID, and the token endpoint accepts
  an identity token for this audience only. The credentials give the same
  value to a provider that takes one argument, so such a provider does not
  need this function. Use it when a different process makes the token, for
  example to tell that process which audience to request.

      WorkOS.WorkloadIdentity.audience("client_01HXYZ")
      #=> "urn:workos:client:client_01HXYZ"
  """
  @spec audience(String.t()) :: String.t()
  def audience(client_id) when is_binary(client_id) and client_id != "",
    do: @audience_prefix <> client_id

  @doc """
  Returns a provider that reads the token from a file: one that another
  process writes, such as a sidecar or an earlier CI step that fetches a new
  token.

  The file is read again on every call, so a rotated token is picked up.
  Surrounding whitespace is trimmed. A missing or empty file is an error.

      WorkOS.WorkloadIdentity.token_file("/run/workos/identity-token")
  """
  @spec token_file(Path.t()) :: (-> {:ok, String.t()} | {:error, String.t()})
  def token_file(path) when is_binary(path), do: fn -> read_file(path) end

  @doc """
  Returns a provider that reads the token from an environment variable.

  The variable is read again on every call. Surrounding whitespace is
  trimmed, so a newline that a shell or a secret store put at the end of the
  value does not reach the token endpoint. An unset or empty variable is an
  error.

      WorkOS.WorkloadIdentity.token_env("MY_IDENTITY_TOKEN")
  """
  @spec token_env(String.t()) :: (-> {:ok, String.t()} | {:error, String.t()})
  def token_env(name) when is_binary(name), do: fn -> read_env(name) end

  defp read_file(path) do
    case File.read(path) do
      {:ok, contents} -> file_token(String.trim(contents), path)
      {:error, reason} -> {:error, "identity token file #{path} could not be read: #{reason}"}
    end
  end

  defp file_token("", path), do: {:error, "identity token file #{path} is empty"}
  defp file_token(token, _path), do: {:ok, token}

  # The value is trimmed as `read_file/1` trims the file. A newline at its end
  # would go out as `%0A`, and the token endpoint would refuse the token.
  defp read_env(name) do
    case String.trim(System.get_env(name, "")) do
      "" -> {:error, "environment variable #{name} is not set or is empty"}
      token -> {:ok, token}
    end
  end
end
