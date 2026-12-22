defmodule IkeEmails.MCP.Monitoring do
  @moduledoc """
  MCP transport and tool traces. Only server-selected fields cross the Sentry
  boundary, never the connection, request, tool arguments or result contents.
  """
  alias AttestoMCP.Server.Telemetry
  alias IkeEmails.Tracing
  alias OpenTelemetry.Ctx

  @http {__MODULE__, :http}
  @worker {__MODULE__, :worker}

  def http(%{request_path: path, method: method} = conn, dispatch)
      when path in ["/mcp", "/mcp/upload", "/.well-known/oauth-protected-resource/mcp"] do
    method = if method in ~w(GET POST PUT DELETE HEAD OPTIONS), do: method, else: "OTHER"
    attrs = %{"http.request.method" => method, "url.path" => path}

    Tracing.span(method <> " " <> path, attrs, :server, fn ->
      previous = Process.put(@http, %{issue_flag: :atomics.new(1, [])})

      try do
        # SSE may have already sent the headers before the handler even started.
        response = dispatch.(conn)
        finish_http(Process.get(@http), response.status)
        response
      catch
        kind, reason -> reraise_exception(kind, reason, __STACKTRACE__)
      after
        if previous, do: Process.put(@http, previous), else: Process.delete(@http)
      end
    end)
  end

  @events [
    [:auth, :authenticate, :stop],
    [:auth, :refusal],
    [:auth, :policy_failure],
    [:auth, :principal_unavailable],
    [:request, :stop],
    [:request, :exception],
    [:request, :timeout],
    [:protocol, :error],
    [:stream, :exception]
  ]

  def attach do
    events = Enum.map(@events, &[:attesto_mcp_server | &1])

    case :telemetry.attach_many(__MODULE__, events, &__MODULE__.handle_event/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  # Only the synchronous events in the HTTP process belong to this request.
  # Starts and stops need not be emitted by the same process.
  def handle_event([:attesto_mcp_server | event], _measurements, metadata, _config) do
    if state = Process.get(@http) do
      Process.put(@http, record(state, event, metadata))
    end

    :ok
  end

  @auth_failures ~w(verifier_unavailable principal_unavailable verifier_failure principal_binding_failure)a
  @auth_outcomes ~w(ok missing_credentials invalid_token token_expired token_not_yet_valid
                     invalid_audience invalid_issuer sender_constraint_mismatch invalid_dpop_proof
                     dpop_replay dpop_nonce_required step_up_required policy_rejected
                     insufficient_scope unauthenticated other)a ++ @auth_failures

  defp record(state, [:auth, :authenticate, :stop], %{outcome: outcome}) do
    Map.put(state, :auth, bounded(outcome, @auth_outcomes))
  end

  defp record(state, [:auth, :refusal], %{category: category}) do
    refusal = bounded(category, [:invalid_credentials, :insufficient_scope, :mount_policy])
    Map.put(state, :refusal, refusal)
  end

  defp record(state, [:auth, event], _) when event in [:policy_failure, :principal_unavailable],
    do: Map.put(state, :auth_failure, true)

  defp record(state, [:request, event], metadata) when event in [:stop, :exception] do
    state =
      case metadata do
        %{method: method} -> Map.put(state, :method, Telemetry.protocol_method(method))
        _ -> state
      end

    case metadata do
      %{outcome: outcome} when outcome in [:cancelled, :worker_unavailable, :handler_exit] ->
        Map.put(state, :terminal, outcome)

      _ ->
        state
    end
  end

  defp record(state, [:protocol, :error], %{outcome: code}) when is_integer(code),
    do: Map.put(state, :protocol_error, code)

  defp record(state, [:request, :timeout], _), do: Map.put(state, :timeout, true)
  defp record(state, [:stream, :exception], _), do: Map.put(state, :delivery_failed, true)
  defp record(state, _, _), do: state

  defp finish_http(state, status) do
    outcome = http_outcome(state, status)

    Tracing.set_attributes(%{
      "http.response.status_code" => status,
      "mcp.outcome" => outcome,
      "mcp.method" => state[:method],
      "mcp.auth.outcome" => state[:auth],
      "mcp.auth.refusal" => state[:refusal],
      "mcp.protocol.error_code" => state[:protocol_error]
    })

    if outcome in [:timeout, :auth_failure, :internal_error, :server_error] do
      issue(Atom.to_string(outcome), state, [])
    end
  end

  defp http_outcome(state, status) do
    code = state[:protocol_error]

    cond do
      state[:timeout] ->
        :timeout

      state[:auth_failure] || state[:auth] in @auth_failures ->
        :auth_failure

      state[:delivery_failed] ->
        :delivery_failed

      state[:terminal] == :cancelled or code == -32800 ->
        :cancelled

      state[:terminal] in [:handler_exit, :worker_unavailable] or code == -32603 ->
        :internal_error

      status in 500..599 ->
        :server_error

      state[:refusal] || status in [401, 403] ->
        :refused

      status == 429 ->
        :rate_limited

      code ->
        :protocol_error

      status in 400..499 ->
        :rejected

      true ->
        :ok
    end
  end

  def context(conn) do
    case Process.get(@http) do
      nil ->
        %{}

      state ->
        user_id = verified_id(conn.assigns[:attesto_mcp_principal])
        Process.put(@http, Map.put(state, :user_id, user_id))
        %{otel: Ctx.get_current(), issue_flag: state.issue_flag}
    end
  end

  # Attesto runs this once in a disposable task. Keep the parent attached until
  # task exit: the exception reporter runs after the tool span has unwound.
  def init_task(_caller, %{host_context: %{otel: otel, issue_flag: flag}} = ctx) do
    Ctx.attach(otel)
    Process.put(@worker, %{issue_flag: flag, user_id: verified_id(ctx[:principal])})
    :ok
  end

  def init_task(_caller, _ctx), do: :ok

  # Only the registered handler supplies the name, never the incoming JSON-RPC.
  def tool(name, user_id, write?, fun) when is_integer(user_id) do
    identity = %{"mcp.tool.name" => name, "user.id" => Integer.to_string(user_id)}

    if state = Process.get(@worker) do
      Process.put(@worker, Map.put(state, :tool, name))
      Tracing.set_attributes(identity)
    end

    attrs = Map.merge(identity, %{"mcp.method" => "tools/call", "mcp.write" => write?})

    Tracing.span("mcp.tools.call " <> name, attrs, :internal, fn ->
      try do
        fun.()
      catch
        kind, reason -> reraise_exception(kind, reason, __STACKTRACE__)
      end
    end)
  end

  @codes ~w(rate_limited storage_unavailable failed forbidden not_found stale_version
            key_reused invalid_fields duplicate_invoice invalid_month invalid_filters
            upload_required browser_required reason_required conflict invalid_proposal
            invalid_candidate has_invoices stale_proposal invalid_invitation)a

  # Attesto sees both branches as successful deliveries of a tool result.
  def result({:ok, _} = result) do
    Tracing.set_attributes(%{"mcp.outcome" => :ok})
    result
  end

  def result({:error, code} = result) do
    outcome =
      case code do
        :rate_limited -> :rate_limited
        failure when failure in [:storage_unavailable, :failed] -> :failure
        _ -> :rejected
      end

    safe_code = if code in @codes, do: code, else: :other
    Tracing.set_attributes(%{"mcp.outcome" => outcome, "mcp.error_code" => safe_code})
    if outcome == :failure, do: issue(Atom.to_string(safe_code), Process.get(@worker), [])
    result
  end

  def report_exception(%{source: source, kind: kind, stacktrace: stacktrace}) do
    source =
      bounded(source, [:handler, :request, :handler_task_init, :context_builder], :internal)

    kind = bounded(kind, [:error, :throw, :exit], :unknown)

    frames =
      for {mod, fun, args, _} <- stacktrace,
          is_atom(mod) and is_atom(fun),
          is_integer(args) or is_list(args) do
        {mod, fun, if(is_list(args), do: length(args), else: args), []}
      end

    issue("#{source}.#{kind}", Process.get(@worker) || Process.get(@http), frames)
  end

  defp bounded(value, allowed, fallback \\ :other) do
    if value in allowed, do: value, else: fallback
  end

  defp issue(_reason, nil, _frames), do: :ok

  defp issue(reason, state, frames) do
    # A worker failure may also surface as both a protocol error and HTTP 500.
    if :atomics.compare_exchange(state.issue_flag, 1, 0, 1) == :ok do
      tool = state[:tool]
      tags = %{"component" => "mcp", "mcp.failure" => reason}

      opts = [
        level: :error,
        event_source: :mcp,
        message: "MCP failure: " <> reason,
        fingerprint: ["mcp", reason, tool || "transport"]
      ]

      opts = if frames == [], do: opts, else: Keyword.put(opts, :stacktrace, frames)
      event = Sentry.Event.create_event(opts)

      # create_event merges process context even when given empty options.
      Sentry.send_event(%{
        event
        | user: if(state[:user_id], do: %{id: state.user_id}, else: %{}),
          request: %Sentry.Interfaces.Request{},
          extra: %{},
          breadcrumbs: [],
          attachments: [],
          tags: if(tool, do: Map.put(tags, "mcp.tool.name", tool), else: tags)
      })
    end

    :ok
  catch
    # Monitoring must not turn a completed operation into a retry.
    _, _ -> :ok
  end

  defp verified_id(%{user_id: id}) when is_integer(id), do: id
  defp verified_id(_), do: nil

  defp reraise_exception(kind, reason, stacktrace) do
    Tracing.set_attributes(%{"mcp.outcome" => :exception})
    :erlang.raise(kind, reason, stacktrace)
  end
end
