defmodule IkeEmailsWeb.Plugs.MCP do
  @moduledoc "Run protected MCP requests before Plug.Parsers consumes their bodies."
  import Plug.Conn
  alias IkeEmails.MCP
  alias MCP.{OAuth, Maintenance, Monitoring}
  alias AttestoMCP.Server
  def init(opts), do: opts

  def call(%{request_path: path} = conn, _)
      when path in ["/mcp", "/.well-known/oauth-protected-resource/mcp", "/mcp/upload"] do
    if MCP.enabled?() do
      Monitoring.http(conn, &dispatch/1) |> halt()
    else
      send_resp(conn, 404, "") |> halt()
    end
  end

  def call(%{path_info: [first, second | _]} = conn, _) do
    case {URI.decode(first), URI.decode(second)} do
      {"oauth", action} ->
        oauth(conn, action == "register")

      {".well-known", endpoint} when endpoint in ["oauth-authorization-server", "jwks.json"] ->
        oauth(conn, false)

      _ ->
        conn
    end
  end

  def call(conn, _), do: conn

  defp dispatch(%{request_path: "/mcp/upload"} = conn),
    do: IkeEmailsWeb.InvoiceTransfer.call(conn)

  defp dispatch(conn) do
    opts =
      Server.Plug.init(
        server: MCP,
        path: "/mcp",
        resource: "/mcp",
        base_url: MCP.origin(),
        context_builder: &Monitoring.context/1,
        auth:
          {Server.Phoenix, :protected_resource_options,
           [:ike_emails, [principal: {OAuth, :verify}]]},
        max_body_bytes: 128_000,
        max_message_bytes: 128_000,
        default_scopes: ["ledger:read"],
        scopes_supported: OAuth.scopes()
      )

    # The legacy SSE handler sets Connection: close for HTTP/1.
    # HTTP/2 clients reject streams containing connection-specific headers.
    conn =
      if conn.method == "GET" and get_http_protocol(conn) == :"HTTP/2",
        do: register_before_send(conn, &delete_resp_header(&1, "connection")),
        else: conn

    Server.Plug.call(conn, opts)
  end

  defp oauth(conn, registration?) do
    cond do
      not MCP.enabled?() ->
        send_resp(conn, 404, "") |> halt()

      not Maintenance.allow?(
        {conn.remote_ip, registration?},
        if(registration?, do: 20, else: 180)
      ) ->
        send_resp(conn, 429, "") |> halt()

      true ->
        # The public discovery document must match the OAuth routes actually mounted.
        conn
        |> put_private(:ike_oauth, true)
        |> put_private(AttestoPhoenix.RouteControls.private_key(), [
          :par,
          :introspection,
          :registration_read,
          :registration_update
        ])
    end
  end

  def read_body(%{private: %{ike_oauth: true}} = conn, opts) do
    AttestoPhoenix.DuplicateParameterGuard.read_body(conn, Keyword.put(opts, :length, 64_000))
  end

  def read_body(conn, opts), do: Plug.Conn.read_body(conn, opts)
end
