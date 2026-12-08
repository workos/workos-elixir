# @oagen-ignore-file

defmodule WorkOS.WorkloadIdentity.Credentials do
  @moduledoc """
  Workload identity credentials: a process that exchanges the workload's
  identity token for a short-lived WorkOS access token, caches it, and
  refreshes it before it expires.

  Start one and pass it to the client. There is no global instance; every
  process has its own cache.

      {:ok, credentials} =
        WorkOS.WorkloadIdentity.Credentials.start_link(
          client_id: "client_...",
          environment_id: "environment_...",
          identity_token_provider: WorkOS.WorkloadIdentity.token_file("/run/workos/identity-token")
        )

      client = WorkOS.Client.new(credentials: credentials)

  In an application, put it in the supervision tree under a name of your
  choosing, so a restarted process is still reachable:

      children = [
        {WorkOS.WorkloadIdentity.Credentials,
         name: MyApp.WorkOSCredentials,
         identity_token_provider: WorkOS.WorkloadIdentity.token_env("MY_IDENTITY_TOKEN")}
      ]

      client = WorkOS.Client.new(credentials: MyApp.WorkOSCredentials)

  ## Options

    * `:identity_token_provider` — required. A function, or a
      `{module, function, args}` tuple, that returns `{:ok, token}` or
      `{:error, reason}`. A function that takes one argument gets the
      audience of the client. See `WorkOS.WorkloadIdentity`.
    * `:client_id` — the M2M application's client ID. Falls back to the
      `WORKOS_CLIENT_ID` environment variable. The audience of the client is
      `urn:workos:client:<client_id>`. WorkOS sets it from the client ID, and
      the credentials do the same. There is no option for it.
    * `:token_url` — the exchange endpoint. Defaults to
      `https://signin.workos.com/oauth2/token`, which serves every
      environment. `nil` and an empty string count as not set. No environment
      variable is read for it. A URL that you set must be an absolute `https`
      URL with a host, because the request carries the workload's identity
      token and the response carries the access token. Anything else is
      refused when the credentials are started: an `http://` URL (`localhost`
      and loopback addresses included), a URL with no scheme or no host, any
      other scheme. A URL that carries a user name or a password is refused
      too. Nothing turns the check off.
    * `:environment_id` — optional, and set only here: no environment
      variable is read for it. When set, it is sent as the
      `x-url-environment-id` header on every API request. When it is left
      out, `nil` or an empty string, the header is not sent. The server binds
      a workload identity client to exactly one environment, so the header
      selects nothing. Setting it is a safety check: a value that names a
      different environment gets `403 environment_mismatch`.
    * `:resource` — the `resource` form field. Defaults to
      `https://api.workos.com`.
    * `:scope` — optional. The `scope` form field. It is left out of the
      exchange when it is not set, `nil` or an empty string. No environment
      variable is read for it.
    * `:name` — registers the process, as in `GenServer.start_link/3`.
    * `:req_options` — extra `Req` options merged into the exchange request
      (advanced; used by tests to inject `plug:`). The exchange is always
      sent to `:token_url`, never retries through Req, never follows a
      redirect and never sends an `Authorization` header, whatever is passed
      here. A `:receive_timeout`, or a `:timeout` in `:connect_options`,
      replaces the 10-second limit of one attempt.

  `WORKOS_CLIENT_ID` is the only environment variable the credentials read.
  An explicit `:client_id` always wins over it, and the variable never turns
  workload identity on by itself. Configuration is fixed once the process
  starts. A missing required option, or a token URL that is not an absolute
  `https` URL, makes `start_link/1` return
  `{:error, %WorkOS.WorkloadIdentityError{code: "invalid_configuration"}}`.
  Its `:description` says which: for example
  `identity_token_provider is required`,
  `token_url must be an absolute https URL`, or
  `token_url must not contain a user name or password`.

  ## Behavior

    * The token is reused until less than `min(60 seconds, 20% of its
      lifetime)` remains. It is refreshed on demand, by the request that finds
      it inside that window; there is no background timer.
    * At most one exchange runs at a time. Callers that arrive while it runs
      wait for its result. A caller that stops waiting (its call times out)
      does not stop the exchange for the others.
    * The exchange has 30 seconds in total, including retries. A failed
      exchange is not cached; the next call starts a new one.
    * One attempt has 10 seconds to connect and 10 seconds for each wait on
      the response. Thus an attempt that stalls leaves time for a retry.
    * A wait before a retry never runs past the 30 seconds. When the wait
      does not fit in the time that is left (a long `Retry-After`, for
      example), the exchange ends immediately with its error.
    * When the process stops, an exchange in progress stops with it.
    * The token is held in memory only.
  """

  use GenServer

  @behaviour WorkOS.Credentials

  alias WorkOS.CredentialSnapshot
  alias WorkOS.WorkloadIdentity.Exchange
  alias WorkOS.WorkloadIdentityError

  @environment_header "x-url-environment-id"
  @default_resource "https://api.workos.com"

  # The WorkOS token endpoint. One URL serves every environment.
  @default_token_url "https://signin.workos.com/oauth2/token"

  # WorkOS sets the audience of a client to this prefix and the client ID.
  # The token endpoint accepts an identity token for that audience only.
  @audience_prefix "urn:workos:client:"
  @exchange_deadline_ms 30_000

  # The limit of one exchange attempt: to connect, and for each wait on the
  # response. The same limit as the provider packages use.
  @exchange_attempt_timeout_ms 10_000

  # A token is refreshed once less than min(60 s, lifetime / 5) remains.
  @refresh_threshold_ms 60_000
  @refresh_lifetime_divisor 5

  # The only environment variable the credentials read.
  @client_id_env "WORKOS_CLIENT_ID"

  # -- public API -------------------------------------------------------------

  @doc """
  Starts a credentials process linked to the caller. See the module
  documentation for options.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    {name, opts} = Keyword.pop(opts, :name)

    with {:ok, config} <- config(opts) do
      GenServer.start_link(__MODULE__, config, if(name, do: [name: name], else: []))
    end
  end

  @doc """
  Returns the snapshot to send one HTTP attempt with: the access token as a
  bearer header, plus the environment header when an environment ID is set.

  Waits for a token exchange when no fresh token is cached, for at most
  `timeout` milliseconds. Giving up does not stop the exchange.
  """
  @impl WorkOS.Credentials
  @spec resolve(GenServer.server(), timeout()) ::
          {:ok, CredentialSnapshot.t()}
          | {:error, WorkloadIdentityError.t() | WorkOS.TransportError.t()}
  def resolve(server, timeout) do
    GenServer.call(server, :resolve, timeout)
  catch
    :exit, {:timeout, _call} ->
      {:error,
       %WorkOS.TransportError{
         message: "Timed out waiting for workload identity credentials.",
         reason: :timeout
       }}

    :exit, _reason ->
      {:error,
       %WorkOS.TransportError{
         message: "The workload identity credentials process is not running.",
         reason: :credentials_unavailable
       }}
  end

  @doc """
  Marks the token of the given generation as rejected, so the next
  `resolve/2` exchanges again. A generation that is no longer current is
  ignored: a late 401 for an old token does not discard a newer one.
  """
  @impl WorkOS.Credentials
  @spec invalidate(GenServer.server(), term()) :: :ok
  def invalidate(server, generation), do: GenServer.cast(server, {:invalidate, generation})

  # -- configuration ----------------------------------------------------------

  defp config(opts) do
    # `:clock`, `:sleep`, `:deadline_ms` and `:attempt_timeout_ms` are test
    # seams.
    opts =
      Keyword.validate!(opts, [
        :client_id,
        :token_url,
        :environment_id,
        :resource,
        :scope,
        :identity_token_provider,
        req_options: [],
        clock: &monotonic_ms/0,
        sleep: &Process.sleep/1,
        deadline_ms: @exchange_deadline_ms,
        attempt_timeout_ms: @exchange_attempt_timeout_ms
      ])

    with {:ok, client_id} <- required(opts, :client_id, @client_id_env),
         {:ok, token_url} <- token_url(opts[:token_url]),
         {:ok, provider} <- provider(opts[:identity_token_provider]) do
      {:ok,
       %{
         client_id: client_id,
         # A provider that takes one argument gets this value on every call.
         audience: @audience_prefix <> client_id,
         token_url: token_url,
         # Optional, and only from the caller: no environment variable is read.
         environment_id: present(opts[:environment_id]),
         resource: present(opts[:resource]) || @default_resource,
         scope: present(opts[:scope]),
         identity_token_provider: provider,
         req_options: opts[:req_options],
         clock: opts[:clock],
         sleep: opts[:sleep],
         deadline_ms: opts[:deadline_ms],
         attempt_timeout_ms: opts[:attempt_timeout_ms]
       }}
    end
  end

  defp required(opts, key, env) do
    case present(opts[key]) || present(System.get_env(env)) do
      nil -> invalid_configuration("#{key} is required (or set #{env})")
      value -> {:ok, value}
    end
  end

  # A token URL that is not set, `nil` or an empty string is the default one.
  # A value of any other type is not a URL, so it gets the same answer as a
  # string that is not an https URL.
  defp token_url(unset) when unset in [nil, ""], do: {:ok, @default_token_url}
  defp token_url(token_url) when is_binary(token_url), do: https_url(token_url)
  defp token_url(_not_a_string), do: not_https()

  # https only: the exchange POST carries the workload's identity token and
  # the response carries the access token. `localhost` and loopback addresses
  # get no exception, and nothing turns the check off: no option, no
  # application config, no environment variable. `URI.new/1` also refuses
  # what is not a URL at all, such as one with a space in it.
  defp https_url(token_url) do
    with {:ok, %URI{scheme: scheme, host: host} = uri} when is_binary(scheme) <-
           URI.new(token_url),
         true <- String.downcase(scheme) == "https" and is_binary(host) and host != "" do
      no_userinfo(uri, token_url)
    else
      _not_https -> not_https()
    end
  end

  defp not_https, do: invalid_configuration("token_url must be an absolute https URL")

  # Req reads a user name and a password in a URL as Basic credentials. The
  # exchange sends no Authorization header: the assertion is the only
  # credential. An empty user name (`https://@host`) is refused too. The
  # description does not repeat the URL, so it cannot show the password.
  defp no_userinfo(%URI{userinfo: nil}, token_url), do: {:ok, token_url}

  defp no_userinfo(_uri, _token_url),
    do: invalid_configuration("token_url must not contain a user name or password")

  defp provider(provider) when is_function(provider, 0) or is_function(provider, 1),
    do: {:ok, provider}

  defp provider({module, function, args} = provider)
       when is_atom(module) and is_atom(function) and is_list(args),
       do: {:ok, provider}

  defp provider(nil), do: invalid_configuration("identity_token_provider is required")

  defp provider(_other) do
    invalid_configuration(
      "identity_token_provider must be a function of arity 0 or 1, " <>
        "or a {module, function, args} tuple"
    )
  end

  defp invalid_configuration(description),
    do: {:error, WorkloadIdentityError.new("invalid_configuration", description)}

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil

  defp monotonic_ms, do: System.monotonic_time(:millisecond)

  # -- server -----------------------------------------------------------------
  #
  # State: the cached token with its lifetime, expiry and generation, and the
  # exchange in flight, if any. The generation starts at 0 with no token and
  # goes up by one each time a token is stored.
  #
  # The token is held as a zero-arity function, in the state and in the
  # exchange task's result. A function prints as `#Function<...>`, so the
  # token cannot show up in a crash report, a stack trace, `:sys.get_state/1`
  # or any other place the state or a message is inspected.

  @impl GenServer
  def init(config) do
    # The exchange task is linked so it stops with this process. Trapping
    # exits keeps a task that dies from taking the cache down with it.
    _ = Process.flag(:trap_exit, true)

    {:ok,
     %{config: config, token: nil, lifetime_ms: 0, expires_at: 0, generation: 0, inflight: nil}}
  end

  @impl GenServer
  def handle_call(:resolve, from, state) do
    if fresh?(state) do
      {:reply, {:ok, snapshot(state)}, state}
    else
      state = join_or_start_exchange(state)
      {:noreply, update_in(state.inflight.waiters, &[from | &1])}
    end
  end

  # An unknown request must not crash the process: the crash would take the
  # cached token with it.
  def handle_call(_request, _from, state), do: {:reply, {:error, :unknown_request}, state}

  @impl GenServer
  def handle_cast({:invalidate, generation}, %{generation: generation} = state),
    do: {:noreply, %{state | token: nil}}

  def handle_cast(_stale_generation_or_unknown, state), do: {:noreply, state}

  @impl GenServer
  def handle_info({ref, result}, %{inflight: %{task: %Task{ref: ref}}} = state) do
    _ = Process.demonitor(ref, [:flush])
    {:noreply, finish(state, result)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{inflight: %{task: %Task{ref: ref}}} = state
      ) do
    {:noreply, finish(state, {:error, stopped("the token exchange stopped unexpectedly")})}
  end

  def handle_info({:exchange_deadline, ref}, %{inflight: %{task: %Task{ref: ref} = task}} = state) do
    result =
      case Task.shutdown(task, :brutal_kill) do
        {:ok, result} ->
          result

        _killed ->
          {:error, stopped("the token exchange did not finish within its deadline")}
      end

    {:noreply, finish(state, result)}
  end

  # Exit signals from finished tasks, and timers or monitors of an exchange
  # that is already over.
  def handle_info(_message, state), do: {:noreply, state}

  # The link stops the exchange task only when this process exits with a
  # reason other than `:normal`, and `GenServer.stop/1` exits with `:normal`.
  # Thus this callback stops the task, for every reason. A task that
  # continued would send one more single-use identity token for each retry,
  # and nothing would read the result.
  @impl GenServer
  def terminate(_reason, %{inflight: %{task: %Task{} = task}}) do
    _ = Task.shutdown(task, :brutal_kill)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # -- cache ------------------------------------------------------------------

  defp fresh?(%{token: nil}), do: false

  defp fresh?(state),
    do: state.expires_at - now(state) >= refresh_threshold(state.lifetime_ms)

  defp refresh_threshold(lifetime_ms),
    do: min(@refresh_threshold_ms, div(lifetime_ms, @refresh_lifetime_divisor))

  defp now(%{config: %{clock: clock}}), do: clock.()

  defp snapshot(state) do
    %CredentialSnapshot{
      headers: [
        {"authorization", "Bearer " <> state.token.()}
        | environment_headers(state.config.environment_id)
      ],
      generation: state.generation,
      recoverable: true
    }
  end

  # The environment header is sent only when an environment ID is set.
  defp environment_headers(nil), do: []
  defp environment_headers(environment_id), do: [{@environment_header, environment_id}]

  # -- shared exchange ----------------------------------------------------------

  # The exchange gets its deadline as a time on the clock. Thus it can end by
  # itself, with the error it has, before a wait that does not fit. The timer
  # stays as the hard limit.
  defp join_or_start_exchange(%{inflight: nil, config: config} = state) do
    deadline_at = now(state) + config.deadline_ms
    task = Task.async(fn -> config |> Exchange.run(deadline_at) |> seal() end)
    timer = Process.send_after(self(), {:exchange_deadline, task.ref}, config.deadline_ms)
    %{state | inflight: %{task: task, timer: timer, waiters: []}}
  end

  defp join_or_start_exchange(state), do: state

  # The token is stored and the in-flight exchange cleared before any waiter
  # is replied to, so a caller that gets an error and calls again starts a
  # new exchange instead of joining the finished one.
  defp finish(%{inflight: %{timer: timer, waiters: waiters}} = state, result) do
    _ = Process.cancel_timer(timer)
    {reply, state} = store(%{state | inflight: nil}, result)
    Enum.each(waiters, &GenServer.reply(&1, reply))
    state
  end

  defp seal({:ok, token, lifetime_ms}), do: {:ok, fn -> token end, lifetime_ms}
  defp seal({:error, error}), do: {:error, error}

  defp store(state, {:ok, token, lifetime_ms}) when is_function(token, 0) do
    state = %{
      state
      | token: token,
        lifetime_ms: lifetime_ms,
        expires_at: now(state) + lifetime_ms,
        generation: state.generation + 1
    }

    {{:ok, snapshot(state)}, state}
  end

  defp store(state, {:error, %WorkloadIdentityError{} = error}), do: {{:error, error}, state}

  defp stopped(description), do: WorkloadIdentityError.new("exchange_failed", description)
end
