# @oagen-ignore-file

defmodule WorkOS.WorkloadIdentity.Exchange do
  @moduledoc false

  # One jwt-bearer token exchange: call the identity token provider, POST the
  # form to the token endpoint, read the access token. Transport failures,
  # 429, 5xx and provider failures are retried with the SDK's own retry count
  # and backoff; the provider is called again and the form rebuilt for every
  # attempt. An OAuth error on any other status is final.
  #
  # `run/2` never raises and never returns either token in an error.
  #
  # The caller (`WorkOS.WorkloadIdentity.Credentials`) gives the deadline of
  # the whole run, as a time on `config.clock`. The run does not start a wait
  # that ends at or after the deadline. It ends with the error it has, so a
  # long `Retry-After` does not hide the answer of the token endpoint. The
  # caller also stops a run that is still in progress at the deadline.

  alias WorkOS.WorkloadIdentityError

  @grant_type "urn:ietf:params:oauth:grant-type:jwt-bearer"
  @default_lifetime_seconds 300

  # Fixed for the exchange POST, whatever other Req options are in effect:
  # this module runs its own retry loop, a redirect is never followed, and no
  # Authorization header is ever sent. `post/2` also removes the deprecated
  # `:follow_redirects` option, which Req reads ahead of `:redirect`, and adds
  # a last request step that removes any `authorization` header, so it does
  # not matter which option or step put one there.
  #
  # `post/2` sets the URL again after the caller's options too. The token URL
  # was checked to be https when the credentials were started, and a `:url`
  # among the Req options must not send the identity token anywhere else.
  @fixed_options [retry: false, redirect: false, decode_body: false, auth: nil]

  @redacted "[redacted]"

  @type result ::
          {:ok, access_token :: String.t(), lifetime_ms :: pos_integer()}
          | {:error, WorkloadIdentityError.t()}

  @spec run(map(), deadline_at :: integer()) :: result()
  def run(config, deadline_at) do
    attempt(config, deadline_at, 0)
  rescue
    exception -> {:error, unexpected(exception.__struct__)}
  catch
    kind, _value -> {:error, unexpected(kind)}
  end

  defp attempt(config, deadline_at, retries) do
    case exchange_once(config) do
      {:retry, error, retry_after_ms} ->
        delay = retry_after_ms || WorkOS.Client.retry_delay(retries)

        if retries < WorkOS.Client.default_max_retries() and
             delay < deadline_at - config.clock.() do
          config.sleep.(delay)
          attempt(config, deadline_at, retries + 1)
        else
          {:error, error}
        end

      result ->
        result
    end
  end

  defp exchange_once(config) do
    with {:ok, assertion} <- assertion(config.identity_token_provider, config.audience),
         {:ok, response} <- post(config, assertion) do
      read(response, assertion)
    end
  end

  # -- identity token provider ------------------------------------------------

  defp assertion(provider, audience) do
    case call(provider, audience) do
      {:ok, token} when is_binary(token) and token != "" ->
        {:ok, token}

      {:ok, _empty} ->
        provider_failed("the provider returned an empty token", :empty_token)

      {:error, reason} ->
        provider_failed(describe(reason), reason)

      _other ->
        provider_failed(
          "the provider did not return {:ok, token} or {:error, reason}",
          :invalid_return
        )
    end
  rescue
    exception -> provider_raised(exception)
  catch
    kind, _value -> provider_failed("the provider stopped with a #{kind}", kind)
  end

  # A function that takes one argument gets the audience of the client, so it
  # can request a token for that audience. A zero-arity function and a
  # `{module, function, args}` tuple are called as they are written: the
  # source of their token already has an audience.
  defp call(provider, _audience) when is_function(provider, 0), do: provider.()
  defp call(provider, audience) when is_function(provider, 1), do: provider.(audience)
  defp call({module, function, args}, _audience), do: apply(module, function, args)

  defp provider_failed(description, reason),
    do: {:retry, WorkloadIdentityError.new("provider_failed", description, reason), nil}

  # An exception the provider raises is reported by its module name alone:
  # neither its message nor the exception itself is kept. Both can hold the
  # token. A provider that matches on the response it fetched raises a
  # `MatchError` when the match fails, and that error prints the whole
  # response. A provider that wants its own words in the error returns
  # `{:error, reason}`.
  defp provider_raised(%{__struct__: module}),
    do: provider_failed("the provider raised #{inspect(module)}", module)

  # The reason a provider returns is its own choice of words, so it is shown.
  # It is described only when it is already text. Other terms are kept in
  # `:reason` and never interpolated.
  defp describe(%{__exception__: true} = exception), do: Exception.message(exception)
  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp describe(_reason), do: ""

  # -- token endpoint ---------------------------------------------------------

  defp post(config, assertion) do
    request =
      [
        method: :post,
        url: config.token_url,
        form: form(config, assertion),
        headers: [{"accept", "application/json"}, {"user-agent", WorkOS.Client.user_agent()}]
      ]
      |> Req.new()
      |> Req.merge(config.req_options)
      |> Req.merge([url: config.token_url] ++ @fixed_options)
      |> Req.Request.delete_option(:follow_redirects)
      |> put_attempt_timeouts(config.attempt_timeout_ms)
      |> Req.Request.append_request_steps(
        workos_no_authorization: &Req.Request.delete_header(&1, "authorization")
      )

    case Req.request(request) do
      {:ok, response} ->
        {:ok, response}

      {:error, exception} ->
        {:retry,
         WorkloadIdentityError.new(
           "exchange_failed",
           transport_description(exception, config.token_url),
           transport_reason(exception)
         ), nil}
    end
  end

  # One attempt has `limit` milliseconds to connect and `limit` milliseconds
  # for each wait on the response. Thus an attempt that stalls leaves time for
  # a retry before the deadline. Without these two limits, an attempt can wait
  # 30 seconds to connect, which is the whole deadline. A timeout that the
  # caller set in the Req options stays as it is.
  #
  # The connect timeout is the same for every attempt. It is not cut to the
  # time that is left. Req starts one connection pool for each different set
  # of connect options, and does not stop it. Req refuses `:connect_options`
  # together with `:finch`, so a caller that brings a Finch pool sets the
  # connect timeout on that pool.
  defp put_attempt_timeouts(request, limit) do
    receive_timeout = Req.Request.get_option(request, :receive_timeout, limit)
    request = Req.Request.merge_options(request, receive_timeout: receive_timeout)

    if Req.Request.get_option(request, :finch) do
      request
    else
      connect_options =
        request
        |> Req.Request.get_option(:connect_options, [])
        |> Keyword.put_new(:timeout, limit)

      Req.Request.merge_options(request, connect_options: connect_options)
    end
  end

  # There is no client secret: the assertion is the credential.
  defp form(config, assertion) do
    fields = [
      grant_type: @grant_type,
      assertion: assertion,
      client_id: config.client_id,
      resource: config.resource
    ]

    if config.scope, do: fields ++ [scope: config.scope], else: fields
  end

  # The status is checked before the body: a 429 or 5xx is retried even when
  # its body has an OAuth error.
  defp read(%Req.Response{status: status} = response, assertion)
       when status == 429 or status in 500..599 do
    {code, description} = oauth_error(decode(response), assertion) || {"exchange_failed", ""}
    {:retry, WorkloadIdentityError.new(code, description), retry_after(response)}
  end

  defp read(%Req.Response{status: status} = response, assertion) do
    body = decode(response)
    oauth_error = oauth_error(body, assertion)

    cond do
      oauth_error ->
        {code, description} = oauth_error
        {:error, WorkloadIdentityError.new(code, description)}

      status in 300..399 ->
        {:error,
         WorkloadIdentityError.new(
           "exchange_failed",
           "the token endpoint answered with a redirect (HTTP #{status}), which is not followed"
         )}

      status == 200 ->
        access_token(body)

      true ->
        {:error,
         WorkloadIdentityError.new(
           "invalid_response",
           "the token endpoint returned HTTP #{status}"
         )}
    end
  end

  defp access_token(%{"access_token" => token} = body) when is_binary(token) and token != "",
    do: {:ok, token, lifetime_ms(body["expires_in"])}

  defp access_token(_body),
    do:
      {:error, WorkloadIdentityError.new("invalid_response", "the response had no access_token")}

  defp lifetime_ms(seconds) when is_number(seconds) and seconds > 0,
    do: max(trunc(seconds * 1000), 1)

  defp lifetime_ms(_absent_or_invalid), do: @default_lifetime_seconds * 1000

  defp decode(%Req.Response{body: body}) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, %{} = decoded} -> decoded
      _other -> nil
    end
  end

  defp decode(_response), do: nil

  # The endpoint's own text goes into the error, and an endpoint may repeat
  # the assertion it was sent in `error` or in `error_description`. Every
  # occurrence is replaced before the error keeps either string, for a final
  # error and for a retried one alike. The description is cut to its limit
  # after that (`WorkloadIdentityError.new/3`), so a cut cannot leave the
  # start of a token behind. The assertion is never empty here: an empty
  # token is a provider failure, and nothing is sent.
  defp oauth_error(%{"error" => code} = body, assertion) when is_binary(code) and code != "",
    do: {scrub(code, assertion), scrub(body["error_description"], assertion)}

  defp oauth_error(_body, _assertion), do: nil

  defp scrub(text, assertion) when is_binary(text),
    do: String.replace(text, assertion, @redacted)

  defp scrub(_absent, _assertion), do: ""

  # `Retry-After` is honored on the statuses where Req honors it for API
  # requests: 429 and 503. Req raises on a value that is neither seconds nor
  # an HTTP date; such a header is ignored and the normal backoff applies.
  defp retry_after(%Req.Response{status: status} = response) when status in [429, 503] do
    Req.Response.get_retry_after(response)
  rescue
    _malformed -> nil
  end

  defp retry_after(_response), do: nil

  # Req's own transport errors carry the socket's reason, an atom or a TLS
  # alert, and nothing from the request. Any other exception is reduced to
  # its module name.
  defp transport_reason(%Req.TransportError{} = exception), do: exception
  defp transport_reason(%{__struct__: module}), do: module

  # The same failure in words, so that a host name that does not resolve
  # reads differently from a refused connection, a timeout and a TLS failure.
  # Of the token URL, only the host and port are named. The usual reasons get
  # a phrase of their own. Any other transport error is put in Req's words,
  # on one line; Req inspects a reason it does not know.
  defp transport_description(exception, token_url) do
    %URI{host: host, port: port} = URI.parse(token_url)
    "the request to #{host}:#{port} failed: #{transport_phrase(exception)}"
  end

  defp transport_phrase(%Req.TransportError{reason: :nxdomain}),
    do: "the host name could not be resolved (nxdomain)"

  defp transport_phrase(%Req.TransportError{reason: :econnrefused}),
    do: "the connection was refused (econnrefused)"

  defp transport_phrase(%Req.TransportError{reason: :timeout}), do: "it timed out (timeout)"

  defp transport_phrase(%Req.TransportError{} = exception),
    do: exception |> Exception.message() |> String.replace(~r/\s+/, " ") |> String.trim()

  defp transport_phrase(%{__struct__: module}), do: inspect(module)

  defp unexpected(what) do
    WorkloadIdentityError.new(
      "exchange_failed",
      "the token exchange stopped unexpectedly (#{inspect(what)})"
    )
  end
end
