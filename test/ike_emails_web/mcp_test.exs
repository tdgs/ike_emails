defmodule IkeEmailsWeb.MCPTest do
  use IkeEmailsWeb.ConnCase, async: false
  alias AttestoMCP.Server
  alias IkeEmails.Accounts
  alias IkeEmails.Accounts.UserInvitation
  alias IkeEmails.MCP
  alias IkeEmails.MCP.Monitoring
  alias IkeEmails.Repo
  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import IkeEmails.Fixtures
  import IkeEmails.SpanCollector
  require Logger

  @origin "https://www.example.com"
  @resource @origin <> "/mcp"
  @redirect "http://localhost:34123/callback"
  @claude "https://claude.ai/api/mcp/auth_callback"
  @scopes "ledger:read ledger:prepare ledger:write offline_access"
  @admin_scopes "ledger:read ledger:prepare ledger:write admin:read admin:invite offline_access"

  setup do
    # Each test has its own sandbox, but the per-IP limiter spans tests.
    :ets.delete(MCP.Maintenance, {{127, 0, 0, 1}, true})
    :ets.delete(MCP.Maintenance, {{127, 0, 0, 1}, false})
    :ok
  end

  defp https(conn), do: %{conn | scheme: :https, port: 443, host: "www.example.com"}
  defp json(conn), do: conn |> https() |> put_req_header("content-type", "application/json")

  defp post_form(path, params) do
    https(build_conn())
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> post(@origin <> path, URI.encode_query(params))
  end

  defp register(redirect, metadata \\ %{client_name: "Codex"}) do
    params = %{
      redirect_uris: List.wrap(redirect),
      token_endpoint_auth_method: "none",
      grant_types: ["authorization_code", "refresh_token"]
    }

    json(build_conn())
    |> post(@origin <> "/oauth/register", Jason.encode!(without_nil(Map.merge(params, metadata))))
  end

  defp without_nil(params), do: Map.reject(params, fn {_, value} -> is_nil(value) end)

  defp query(conn),
    do: redirected_to(conn) |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

  defp authorize(user, id, redirect, scopes \\ @scopes) do
    verifier = Base.url_encode64(:crypto.strong_rand_bytes(48), padding: false)
    challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

    params = %{
      client_id: id,
      redirect_uri: redirect,
      scope: scopes,
      resource: @resource,
      response_type: "code",
      state: "abc",
      code_challenge: challenge,
      code_challenge_method: "S256"
    }

    conn =
      build_conn()
      |> https()
      |> log_in_user(user)
      |> get(@origin <> "/oauth/authorize?" <> URI.encode_query(without_nil(params)))

    {conn, verifier}
  end

  defp consent_request(user, opts \\ []) do
    redirect = Keyword.get(opts, :redirect, @redirect)
    metadata = Keyword.get(opts, :registration, %{client_name: "Codex"})
    scopes = Keyword.get(opts, :scope, @scopes)
    %{"client_id" => id} = register(redirect, metadata) |> json_response(201)
    {conn, verifier} = authorize(user, id, redirect, scopes)
    %{"view" => view} = query(conn)
    conn = conn |> recycle() |> https() |> get(@origin <> redirected_to(conn))

    document = LazyHTML.from_document(html_response(conn, 200))
    duration = document |> LazyHTML.query("#mcp-consent #mcp-duration") |> LazyHTML.text()
    assert duration =~ Keyword.get(opts, :duration, "90 days")

    {conn, view, id, verifier}
  end

  defp allow(conn, view, params) do
    conn
    |> recycle()
    |> https()
    |> put_req_header("origin", @origin)
    |> post(
      @origin <> "/oauth/consent",
      Map.merge(%{"view" => view, "decision" => "allow"}, params)
    )
  end

  defp code_params(user, level, opts \\ []) do
    redirect = Keyword.get(opts, :redirect, @redirect)
    {conn, view, id, verifier} = consent_request(user, opts)

    conn =
      allow(conn, view, %{
        "level" => level,
        "admin" => Keyword.get(opts, :admin, ""),
        "password" => Keyword.get(opts, :password, valid_user_password())
      })

    conn = conn |> recycle() |> https() |> get(@origin <> redirected_to(conn))
    assert [^redirect, _] = String.split(redirected_to(conn), "?", parts: 2)
    %{"code" => code, "state" => "abc"} = query(conn)

    %{
      grant_type: "authorization_code",
      code: code,
      redirect_uri: redirect,
      client_id: id,
      resource: @resource,
      code_verifier: verifier
    }
  end

  defp tokens(user, level, opts \\ []) do
    params = code_params(user, level, opts)
    {params.client_id, post_form("/oauth/token", params) |> json_response(200)}
  end

  defp rpc(token, method, params \\ %{}) do
    params =
      Map.put(params, "_meta", %{
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientInfo" => %{"name" => "test", "version" => "1"},
        "io.modelcontextprotocol/clientCapabilities" => %{}
      })

    conn =
      json(build_conn())
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> put_req_header("mcp-method", method)

    conn = if params["name"], do: put_req_header(conn, "mcp-name", params["name"]), else: conn
    post(conn, "/mcp", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params}))
  end

  defp discovered_scopes do
    %{"resource" => @resource, "scopes_supported" => scopes} =
      https(build_conn())
      |> get(@origin <> "/.well-known/oauth-protected-resource/mcp")
      |> json_response(200)

    assert Enum.sort(scopes) ==
             ~w(admin:invite admin:read ledger:prepare ledger:read ledger:write)

    Enum.join(scopes, " ")
  end

  test "discovery, registration and isolation from crawler authentication" do
    assert %{"issuer" => @origin} =
             metadata =
             https(build_conn())
             |> get(@origin <> "/.well-known/oauth-authorization-server")
             |> json_response(200)

    refute Map.has_key?(metadata, "introspection_endpoint")
    refute Map.has_key?(metadata, "pushed_authorization_request_endpoint")
    assert metadata["code_challenge_methods_supported"] == ["S256"]
    assert "offline_access" in metadata["scopes_supported"]
    assert "refresh_token" in metadata["grant_types_supported"]
    assert register("https://example.org/callback").status == 400
    assert rpc(IkeEmailsWeb.ApiToken.generate(user_fixture()), "tools/list").status == 401
  end

  describe "Claude hosted connector" do
    test "registers the exact public callback with default and web application types" do
      for metadata <- [%{}, %{application_type: "web", client_name: "Claude"}] do
        assert %{
                 "client_id" => id,
                 "redirect_uris" => [@claude],
                 "token_endpoint_auth_method" => "none",
                 "grant_types" => ["authorization_code", "refresh_token"]
               } = register(@claude, metadata) |> json_response(201)

        assert {:ok, client} = MCP.OAuth.client(id)
        assert client.name == Map.get(metadata, :client_name, "Claude (hosted)")
        refute MCP.OAuth.native?(client)
      end
    end

    test "rejects mixed or inexact callbacks even when named Claude" do
      for redirect <- [
            [@claude, @redirect],
            [@redirect, @claude],
            "https://claude.ai.example.org/api/mcp/auth_callback",
            "https://claude.ai:443/api/mcp/auth_callback",
            "http://claude.ai/api/mcp/auth_callback",
            @claude <> "/other",
            @claude <> "?next=other",
            @claude <> "#fragment"
          ] do
        assert register(redirect, %{client_name: "Claude"}).status == 400
      end
    end

    test "rejects callback substitutions before consent and at code exchange" do
      user = user_fixture()
      %{"client_id" => id} = register(@claude) |> json_response(201)

      for uri <- [@redirect, "https://claude.ai:443/api/mcp/auth_callback", @claude <> "/other"] do
        {conn, _} = authorize(user, id, uri)
        assert conn.status == 400
        assert get_resp_header(conn, "location") == []
      end

      params = code_params(user, "ledger:read", redirect: @claude)
      assert post_form("/oauth/token", %{params | redirect_uri: @redirect}).status == 400
    end

    test "the destination, not the supplied name, determines the warning and native port policy" do
      user = user_fixture()
      {local, _, id, _} = consent_request(user, registration: %{client_name: "Claude"})
      native = LazyHTML.from_document(html_response(local, 200))
      refute Enum.any?(LazyHTML.query(native, "#claude-hosted-consent"))
      assert LazyHTML.text(native) =~ "started on this device"
      {other_port, _} = authorize(user, id, "http://localhost:42345/callback")
      assert %{"view" => _} = query(other_port)

      {hosted, _, _, _} =
        consent_request(user, redirect: @claude, registration: %{client_name: "Other name"})

      doc = LazyHTML.from_document(html_response(hosted, 200))
      warning = LazyHTML.query(doc, "#claude-hosted-consent") |> LazyHTML.text()
      assert warning =~ "Anthropic"
      assert warning =~ @claude
      assert LazyHTML.text(doc) =~ "Other name"
      assert LazyHTML.text(doc) =~ user.email

      assert LazyHTML.attribute(LazyHTML.query(doc, "#mcp-level option[selected]"), "value") == [
               "ledger:read"
             ]

      assert LazyHTML.attribute(LazyHTML.query(doc, "#mcp-level option"), "value") ==
               ~w(ledger:read ledger:prepare ledger:write)

      {limited, _, _, _} =
        consent_request(user, redirect: @claude, registration: %{}, scope: "ledger:read")

      options =
        LazyHTML.from_document(html_response(limited, 200)) |> LazyHTML.query("#mcp-level option")

      assert LazyHTML.attribute(options, "value") == ["ledger:read"]
    end

    test "renews read access using only the discovered ledger scopes" do
      scopes = discovered_scopes()

      {client, token} =
        tokens(user_fixture(), "ledger:read",
          redirect: @claude,
          registration: %{scope: scopes},
          scope: scopes
        )

      assert token["scope"] == "ledger:read"
      assert_read_rotation(client, token["refresh_token"])
    end

    test "read access stays narrow after rotation and revoking it leaves other grants intact" do
      scope = user_scope_fixture()
      native = grant(scope, "read")

      {client, %{"access_token" => first, "refresh_token" => refresh}} =
        tokens(scope.user, "ledger:read", redirect: @claude)

      assert %{"access_token" => next, "refresh_token" => rotated} =
               post_form("/oauth/token", %{
                 client_id: client,
                 grant_type: "refresh_token",
                 refresh_token: refresh,
                 resource: @resource
               })
               |> json_response(200)

      refute rotated == refresh

      for token <- [first, next] do
        names = tools(token)
        assert length(names) == 10
        refute "propose_invoice_match" in names
        refute "update_invoice" in names
        assert %{"running" => false} = call(token, "get_bank_sync_status", %{})
      end

      connection = Enum.find(MCP.connections(scope), &(&1.client_id == client))
      :ok = MCP.revoke(scope, connection.id)
      assert rpc(next, "tools/list").status == 401
      assert rpc(native, "tools/list").status == 200
    end

    test "prepare does not grant direct edits, which are available with password confirmation" do
      user = user_fixture()
      {_, %{"access_token" => prepare}} = tokens(user, "ledger:prepare", redirect: @claude)
      names = tools(prepare)
      assert "propose_invoice_match" in names
      refute "update_invoice" in names
      {_, %{"access_token" => write}} = tokens(user, "ledger:write", redirect: @claude)
      assert "update_invoice" in tools(write)
    end
  end

  test "consent, authenticated tool catalog and immediate disconnection" do
    scope = user_scope_fixture()
    {_, %{"access_token" => token}} = tokens(scope.user, "ledger:read")
    assert %{"result" => %{"tools" => _}} = rpc(token, "tools/list") |> json_response(200)
    [c] = MCP.connections(scope)
    refute "ledger:write" in c.scopes
    :ok = MCP.revoke(scope, c.id)
    assert rpc(token, "tools/list").status == 401
  end

  defp tools(token) do
    %{"result" => %{"tools" => tools}} = rpc(token, "tools/list") |> json_response(200)
    Enum.map(tools, & &1["name"])
  end

  defp call(token, name, args) do
    result =
      rpc(token, "tools/call", %{"name" => name, "arguments" => args}) |> json_response(200)

    assert %{"result" => %{"structuredContent" => content}} = result
    content
  end

  defp edit(token, name, args) do
    call(token, name, Map.put_new(args, :idempotency_key, Ecto.UUID.generate()))
  end

  defp grant(scope, level) do
    {_, %{"access_token" => token}} = tokens(scope.user, "ledger:" <> level)
    token
  end

  defp admin_scope do
    {:ok, admin} = Accounts.promote_admin(user_fixture().email)
    user_scope_fixture(admin)
  end

  defp admin_tokens(scope, admin, opts \\ []) do
    tokens(scope.user, "ledger:read", [scope: @admin_scopes, admin: admin] ++ opts)
  end

  defp admin_grant(scope, admin) do
    {_, %{"access_token" => token}} = admin_tokens(scope, admin)
    token
  end

  defp setup_token(%{"setup_url" => url}) do
    prefix = @origin <> "/setup#"
    assert String.starts_with?(url, prefix)
    String.replace_prefix(url, prefix, "")
  end

  describe "admin tools" do
    test "are offered to admins only, and a forged choice creates no connection" do
      {conn, _, _, _} = consent_request(admin_scope().user, scope: @admin_scopes)
      page = LazyHTML.from_document(html_response(conn, 200))

      assert LazyHTML.attribute(LazyHTML.query(page, "#mcp-admin-level option"), "value") ==
               ["", "admin:read", "admin:invite"]

      assert LazyHTML.attribute(
               LazyHTML.query(page, "#mcp-admin-level option[selected]"),
               "value"
             ) == [""]

      text = LazyHTML.text(LazyHTML.query(page, "#mcp-consent"))
      assert text =~ "shares the email and roles of every user"
      assert text =~ "also lets it create setup links"
      assert text =~ "required for direct editing or inviting users"

      regular = user_scope_fixture()
      {conn, view, _, _} = consent_request(regular.user, scope: @admin_scopes)
      page = LazyHTML.from_document(html_response(conn, 200))
      refute Enum.any?(LazyHTML.query(page, "#mcp-admin-level"))
      text = LazyHTML.text(LazyHTML.query(page, "#mcp-consent"))
      refute text =~ "View users and invites"
      refute text =~ "Invite users"
      assert text =~ "required for direct editing only"

      forged = allow(conn, view, %{"level" => "ledger:read", "admin" => "admin:read"})
      assert text_response(forged, 400) =~ "Restart the connection"
      assert MCP.connections(regular) == []
    end

    test "a regular user can still connect a client that asks for every scope" do
      scope = user_scope_fixture()
      token = admin_grant(scope, "")
      assert length(tools(token)) == 10
      assert [%{scopes: ["ledger:read", "offline_access"]}] = MCP.connections(scope)
    end

    test "each admin scope needs the scopes below it" do
      %{"client_id" => id} = register(@redirect) |> json_response(201)
      {:ok, client} = MCP.OAuth.client(id)

      for scopes <- [["admin:read"], ["ledger:read", "admin:invite"]] do
        assert {:error, :invalid_scope} = MCP.OAuth.authorize(client, scopes)
      end

      scopes = ["ledger:read", "admin:read"]
      assert {:ok, ^scopes} = MCP.OAuth.authorize(client, scopes)
    end

    test "a client registered for the whole ledger before the admin scopes can ask for them" do
      ledger = ~w(ledger:read ledger:prepare ledger:write)

      {id, token} =
        tokens(admin_scope().user, "ledger:read",
          registration: %{scope: Enum.join(ledger, " ")},
          scope: discovered_scopes(),
          admin: "admin:read"
        )

      assert {:ok, %{scopes: ^ledger}} = MCP.OAuth.client(id)
      assert token["scope"] == "ledger:read admin:read"
      {access, _next} = rotate(id, token["refresh_token"])
      assert "list_users" in tools(access)
    end

    test "a client registered for less than the whole ledger cannot ask for admin scopes" do
      user = admin_scope().user

      for registered <- ["ledger:read", "ledger:read ledger:prepare"] do
        %{"client_id" => id} = register(@redirect, %{scope: registered}) |> json_response(201)
        {conn, _} = authorize(user, id, @redirect, "ledger:read admin:read")
        assert %{"error" => "invalid_scope"} = query(conn)
      end
    end

    test "are off unless the admin chooses them" do
      names = tools(admin_grant(admin_scope(), ""))
      assert length(names) == 10

      for name <- ~w(list_users list_pending_invitations create_invitation) do
        refute name in names
      end
    end

    test "viewing lists users and invitations without their secrets", %{conn: conn} do
      import Phoenix.LiveViewTest
      scope = admin_scope()
      user = user_fixture()
      {:ok, _} = Accounts.invite_user(scope, "new@example.com")
      ledger = tools(admin_grant(scope, ""))
      [%{id: ledger_id}] = MCP.connections(scope)
      token = admin_grant(scope, "admin:read")

      assert Enum.sort(tools(token) -- ledger) == ["list_pending_invitations", "list_users"]
      assert %{"users" => users, "page" => 1, "pages" => 1} = call(token, "list_users", %{})
      assert %{"id" => user.id, "email" => user.email, "roles" => ["user"]} in users

      assert %{"invitations" => [%{"email" => "new@example.com"} = invitation]} =
               call(token, "list_pending_invitations", %{})

      assert Enum.sort(Map.keys(invitation)) == ["email", "expires_at", "id"]

      c = Enum.find(MCP.connections(scope), &(&1.id != ledger_id))
      {:ok, view, _} = conn |> log_in_user(scope.user) |> live("/settings")
      assert has_element?(view, "#connections-#{c.id}", "Read only · View users and invites")
    end

    test "viewing does not allow inviting even after protocol authorization" do
      scope = admin_scope()
      admin_grant(scope, "admin:read")
      [connection] = MCP.connections(scope)

      assert {:error, :forbidden} =
               MCP.Operations.call(
                 %{id: connection.id, user_id: scope.user.id, client_id: connection.client_id},
                 MCP.OAuth.required("admin:invite"),
                 "create_invitation",
                 %{"email" => "new@example.com", "idempotency_key" => "invite-1"},
                 true
               )

      refute Repo.exists?(UserInvitation)
    end

    test "inviting returns one working link for a key, and takes no token from the client" do
      token = admin_grant(admin_scope(), "admin:invite")
      assert length(tools(token)) == 13
      args = %{email: " New@Example.COM ", idempotency_key: "invite-1"}

      assert %{"error" => %{"code" => _}} =
               rpc(token, "tools/call", %{
                 "name" => "create_invitation",
                 "arguments" => Map.put(args, :token, String.duplicate("x", 43))
               })
               |> json_response(200)

      refute Repo.exists?(UserInvitation)

      assert %{"email" => "new@example.com", "expires_at" => _} =
               result = edit(token, "create_invitation", args)

      assert {:ok, "new@example.com"} = Accounts.invitation_email(setup_token(result))
      assert ^result = edit(token, "create_invitation", args)
      assert Repo.aggregate(UserInvitation, :count) == 1

      assert %{"error" => "key_reused"} =
               edit(token, "create_invitation", %{args | email: "other@example.com"})

      assert Repo.aggregate(UserInvitation, :count) == 1
    end

    test "the same key gives each connection its own link" do
      scope = admin_scope()
      args = %{email: "new@example.com", idempotency_key: "invite-1"}

      [first, second] =
        for _ <- 1..2 do
          setup_token(edit(admin_grant(scope, "admin:invite"), "create_invitation", args))
        end

      refute first == second
    end

    test "the link depends on the secret of the server" do
      config = Application.fetch_env!(:ike_emails, IkeEmailsWeb.Endpoint)
      configure = &IkeEmailsWeb.Endpoint.config_change([{IkeEmailsWeb.Endpoint, &1}], [])
      on_exit(fn -> configure.(config) end)

      token = admin_grant(admin_scope(), "admin:invite")
      args = %{email: "new@example.com", idempotency_key: "invite-1"}
      result = edit(token, "create_invitation", args)

      configure.(Keyword.put(config, :secret_key_base, String.duplicate("x", 64)))
      assert %{"error" => "invalid_invitation"} = edit(token, "create_invitation", args)

      configure.(config)
      assert ^result = edit(token, "create_invitation", args)
    end

    test "the receipt and the traces hold neither the link nor the address" do
      collect_spans(%{})
      token = admin_grant(admin_scope(), "admin:invite")
      result = edit(token, "create_invitation", %{email: "private@example.com"})
      secrets = [setup_token(result), "private@example.com"]

      event = Repo.one!(MCP.Event)
      assert event.path == "/admin"
      for secret <- secrets, do: refute(inspect(event, limit: :infinity) =~ secret)
      assert_private(await_spans(2), secrets)
    end

    test "the log holds neither the link nor the address at any level" do
      level = Logger.level()

      on_exit(fn ->
        Logger.configure(level: level)
        Logger.delete_module_level(Ecto.Adapters.SQL)
      end)

      token = admin_grant(admin_scope(), "admin:invite")
      Logger.configure(level: :debug)
      # Ecto logs the query params, with the address, at debug. Production logs from info.
      Logger.put_module_level(Ecto.Adapters.SQL, :info)

      {result, log} =
        with_log([level: :debug], fn ->
          Logger.debug("debug-is-captured")
          Logger.info("info-is-captured")
          edit(token, "create_invitation", %{email: "private@example.com"})
        end)

      assert log =~ "debug-is-captured"
      assert log =~ "info-is-captured"
      for secret <- [setup_token(result), "private@example.com"], do: refute(log =~ secret)
    end

    test "a retry does not return a replaced or an accepted link" do
      token = admin_grant(admin_scope(), "admin:invite")
      invite = &edit(token, "create_invitation", %{email: "new@example.com", idempotency_key: &1})
      first = setup_token(invite.("first"))
      second = setup_token(invite.("second"))
      refute first == second
      assert %{"error" => "invalid_invitation"} = invite.("first")

      assert {:ok, _} = Accounts.accept_invitation(second, "a long enough password")
      collect_spans(%{})
      assert %{"error" => "invalid_invitation"} = invite.("second")
      [_, tool] = await_spans(2)
      assert tool.attributes["mcp.error_code"] == "invalid_invitation"
      refute Repo.exists?(UserInvitation)
    end

    test "malformed and registered addresses are refused" do
      token = admin_grant(admin_scope(), "admin:invite")

      for email <- ["no-at-sign", user_fixture().email] do
        assert %{"error" => "invalid_fields"} = edit(token, "create_invitation", %{email: email})
      end

      refute Repo.exists?(UserInvitation)
    end

    test "losing the admin role stops the admin tools but not the ledger or renewal" do
      scope = admin_scope()

      {client, %{"access_token" => token, "refresh_token" => refresh}} =
        admin_tokens(scope, "admin:invite")

      assert %{"users" => _} = call(token, "list_users", %{})
      used = %{email: "invited@example.com", idempotency_key: "used"}
      assert %{"setup_url" => _} = edit(token, "create_invitation", used)
      {:ok, _} = Accounts.set_user_admin(admin_scope(), scope.user.id, false)
      {renewed, _} = rotate(client, refresh)

      for access <- [token, renewed] do
        assert %{"error" => "forbidden"} = call(access, "list_users", %{})
        assert %{"error" => "forbidden"} = call(access, "list_pending_invitations", %{})

        assert %{"error" => "forbidden"} =
                 edit(access, "create_invitation", %{email: "new@example.com"})

        # The receipt of the used key must not lead back to the link.
        assert %{"error" => "forbidden"} = edit(access, "create_invitation", used)
        assert %{"running" => false} = call(access, "get_bank_sync_status", %{})
      end

      assert [%{email: "invited@example.com"}] = Repo.all(UserInvitation)
    end

    test "losing the admin role while an invitation or its retry waits for the grant" do
      # The locks need connections of their own, so these rows are committed.
      unboxed = &Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, &1)
      client_id = "race-#{Ecto.UUID.generate()}"
      emails = for name <- ~w(actor target old new), do: "#{name}-#{client_id}@example.com"
      [actor_email, target_email, old_email, new_email] = emails

      on_exit(fn ->
        unboxed.(fn ->
          Repo.delete_all(from i in UserInvitation, where: i.email in ^emails)
          Repo.delete_all(from u in Accounts.User, where: u.email in ^emails)
          Repo.delete_all(from c in MCP.Client, where: c.id == ^client_id)
        end)
      end)

      required = MCP.OAuth.required("admin:invite")

      {actor, target, grant} =
        unboxed.(fn ->
          [actor, target] =
            for email <- [actor_email, target_email] do
              user_fixture(%{email: email})
              {:ok, admin} = Accounts.promote_admin(email)
              admin
            end

          Repo.insert!(%MCP.Client{
            id: client_id,
            name: "Race",
            redirect_uris: [@redirect],
            scopes: required
          })

          {actor, target, MCP.OAuth.connect(target.id, client_id, required)}
        end)

      invite = fn key, email ->
        MCP.Operations.call(
          %{id: grant.id, user_id: target.id, client_id: client_id},
          required,
          "create_invitation",
          %{"idempotency_key" => key, "email" => email},
          true
        )
      end

      assert {:ok, %{"setup_url" => _}} = unboxed.(fn -> invite.("old", old_email) end)
      test = self()

      {:ok, calls} =
        unboxed.(fn ->
          Repo.transact(fn ->
            Repo.one!(from c in MCP.Connection, where: c.id == ^grant.id, lock: "FOR UPDATE")

            calls =
              for {key, email} <- [{"old", old_email}, {"new", new_email}] do
                task =
                  Task.async(fn ->
                    unboxed.(fn ->
                      %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
                      send(test, {key, backend})
                      invite.(key, email)
                    end)
                  end)

                assert_receive {^key, backend}, 5_000
                await_blocked(backend)
                task
              end

            demote = fn ->
              unboxed.(fn ->
                Accounts.set_user_admin(user_scope_fixture(actor), target.id, false)
              end)
            end

            assert {:ok, %{roles: roles}} = demote |> Task.async() |> Task.await()
            refute :admin in roles
            {:ok, calls}
          end)
        end)

      assert Task.await_many(calls) == [{:error, :forbidden}, {:error, :forbidden}]

      refute unboxed.(fn ->
               Repo.exists?(from i in UserInvitation, where: i.email == ^new_email)
             end)
    end

    # Until another connection holds a lock the backend waits for
    defp await_blocked(backend, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
      %{rows: [[blocked?]]} =
        Repo.query!("SELECT cardinality(pg_blocking_pids($1)) > 0", [backend])

      cond do
        blocked? -> :ok
        System.monotonic_time(:millisecond) > deadline -> flunk("The call does not wait")
        true -> await_blocked(backend, deadline)
      end
    end

    test "losing the admin role while the consent page is open" do
      scope = admin_scope()
      {conn, view, _, _} = consent_request(scope.user, scope: @admin_scopes)
      {:ok, _} = Accounts.set_user_admin(admin_scope(), scope.user.id, false)

      conn = allow(conn, view, %{"level" => "ledger:read", "admin" => "admin:read"})
      assert text_response(conn, 400) =~ "Restart the connection"
      assert MCP.connections(scope) == []
    end

    test "losing the admin role before approving ledger access asks once more" do
      scope = admin_scope()
      {conn, view, _, _} = consent_request(scope.user, scope: @admin_scopes)
      {:ok, _} = Accounts.set_user_admin(admin_scope(), scope.user.id, false)

      assert_asked_once_more(conn, view, scope, [])
    end

    test "gaining the admin role before approving ledger access asks once more" do
      scope = user_scope_fixture()
      {conn, view, _, _} = consent_request(scope.user, scope: @admin_scopes)
      {:ok, _} = Accounts.promote_admin(scope.user.email)

      assert_asked_once_more(conn, view, scope, ["", "admin:read", "admin:invite"])
    end

    defp assert_asked_once_more(conn, view, scope, admin_options) do
      choice = %{"level" => "ledger:read", "admin" => ""}
      conn = conn |> allow(view, choice) |> follow()
      assert %{"view" => next} = query(conn)
      assert next != view
      assert MCP.connections(scope) == []

      conn = follow(conn)
      page = LazyHTML.from_document(html_response(conn, 200))

      assert LazyHTML.attribute(LazyHTML.query(page, "#mcp-admin-level option"), "value") ==
               admin_options

      conn = conn |> allow(next, choice) |> follow()
      assert %{"code" => _} = query(conn)
      assert [%{scopes: ["ledger:read", "offline_access"]}] = MCP.connections(scope)
    end

    defp follow(conn), do: conn |> recycle() |> https() |> get(@origin <> redirected_to(conn))

    test "inviting needs the password and viewing does not" do
      scope = admin_scope()
      {conn, view, _, _} = consent_request(scope.user, scope: @admin_scopes)

      failed =
        allow(conn, view, %{
          "level" => "ledger:read",
          "admin" => "admin:invite",
          "password" => "invalid"
        })

      assert query(failed) == %{"view" => view}
      assert MCP.connections(scope) == []

      {_, %{"access_token" => token}} = admin_tokens(scope, "admin:read", password: "")
      assert "list_users" in tools(token)
    end
  end

  defp upload(ticket, pdf) do
    https(build_conn())
    |> put_req_header("content-type", "application/pdf")
    |> put_req_header("authorization", "Bearer " <> ticket["upload_token"])
    |> put(ticket["upload_url"], pdf)
  end

  describe "MCP monitoring" do
    setup :collect_spans

    setup do
      assert is_nil(Sentry.Config.dsn())
      Process.register(self(), IkeEmails.SentryCollector)
      :ok
    end

    test "correlates each call with its own grant even when the JSON-RPC id is reused" do
      owner = user_scope_fixture()
      other = user_scope_fixture()
      tx = transaction_fixture(owner, %{description: "private-payment-marker"})
      token = grant(owner, "read")
      second = grant(other, "read")
      [connection] = MCP.connections(owner)
      refute_receive {:span, _}

      assert length(tools(token)) == 10
      assert %{"id" => id} = call(token, "get_transaction", %{transaction_id: tx.id})
      assert id == tx.id
      assert %{"error" => "not_found"} = call(second, "get_transaction", %{transaction_id: id})

      assert %{"transactions" => []} =
               call(token, "search_transactions", %{search: "secret-query"})

      assert %{"error" => %{"code" => code}} =
               rpc(token, "tools/call", %{
                 "name" => "search_transactions",
                 "arguments" => %{user_id: other.user.id}
               })
               |> json_response(200)

      [list, first, read, next, rejected, search, query, invalid] = spans = await_spans(8)
      assert list.name == "POST /mcp"

      assert list.attributes == %{
               "http.request.method" => "POST",
               "url.path" => "/mcp",
               "http.response.status_code" => 200,
               "mcp.auth.outcome" => "ok",
               "mcp.method" => "tools/list",
               "mcp.outcome" => "ok"
             }

      assert_tool(first, read, owner, "get_transaction", false, "ok")
      assert_tool(next, rejected, other, "get_transaction", false, "rejected", "not_found")
      assert_tool(search, query, owner, "search_transactions", false, "ok")
      refute first.trace_id == next.trace_id
      assert invalid.attributes["mcp.outcome"] == "protocol_error"
      assert invalid.attributes["mcp.protocol.error_code"] == code
      refute Map.has_key?(invalid.attributes, "user.id")

      assert_private(spans, [
        "private-payment-marker",
        "secret-query",
        token,
        second,
        connection.id,
        connection.client_id
      ])

      refute_received {:mcp_issue, _}
    end

    test "records retries separately without repeating a write or tracing the PDF or ticket" do
      scope = user_scope_fixture()
      token = grant(scope, "prepare")

      args = %{
        filename: "private-invoice.pdf",
        fields: %{number: "private-invoice-number"},
        idempotency_key: "private-retry-key"
      }

      ticket = edit(token, "prepare_invoice_upload", args)
      assert ^ticket = edit(token, "prepare_invoice_upload", args)
      assert [%{operation: "prepare_invoice_upload"}] = MCP.activity(scope, 1)
      assert IkeEmails.Repo.aggregate(MCP.Draft, :count) == 1
      pdf = pdf_fixture()
      assert upload(ticket, "private-invalid-pdf").status == 422
      assert upload(ticket, pdf).status == 200
      assert upload(ticket, pdf).status == 403

      [http, write, retry, repeated, invalid, uploaded, reused] = spans = await_spans(7)
      assert_tool(http, write, scope, "prepare_invoice_upload", true, "ok")
      assert_tool(retry, repeated, scope, "prepare_invoice_upload", true, "ok")
      refute http.trace_id == retry.trace_id

      for {span, status, outcome} <- [
            {invalid, 422, "rejected"},
            {uploaded, 200, "ok"},
            {reused, 403, "refused"}
          ] do
        assert span.name == "PUT /mcp/upload"

        assert span.attributes == %{
                 "http.request.method" => "PUT",
                 "url.path" => "/mcp/upload",
                 "http.response.status_code" => status,
                 "mcp.outcome" => outcome
               }
      end

      assert_private(spans, [
        token,
        args.filename,
        args.idempotency_key,
        args.fields.number,
        "private-invalid-pdf",
        "test invoice",
        ticket["upload_token"]
      ])

      refute_received {:mcp_issue, _}
    end

    test "discovery, invalid bearer and foreign origin are transport only" do
      path = "/.well-known/oauth-protected-resource/mcp"
      assert get(https(build_conn()), @origin <> path).status == 200
      assert rpc("private-invalid-bearer", "tools/list").status == 401

      conn =
        json(build_conn())
        |> put_req_header("origin", "https://foreign.example.org")
        |> post("/mcp", "{}")

      assert conn.status == 403
      [discovery, auth, foreign] = spans = await_spans(3)
      assert discovery.name == "GET " <> path
      assert discovery.attributes["mcp.outcome"] == "ok"
      assert auth.attributes["http.response.status_code"] == 401
      assert auth.attributes["mcp.outcome"] == "refused"
      assert auth.attributes["mcp.auth.refusal"] == "invalid_credentials"
      assert auth.attributes["mcp.auth.outcome"] in ["invalid_token", "unauthenticated"]
      assert foreign.attributes["mcp.outcome"] == "refused"
      for span <- spans, do: refute(Map.has_key?(span.attributes, "user.id"))
      assert_private(spans, ["private-invalid-bearer", "foreign.example.org"])
      refute_received {:mcp_issue, _}
    end

    test "service failures produce issues, disconnects and cancellations do not leak into later requests" do
      seed_context()

      transport = fn path, status, events ->
        Monitoring.http(Plug.Test.conn(:put, path), fn conn ->
          for {suffix, meta} <- events do
            :telemetry.execute([:attesto_mcp_server | suffix], %{count: 1}, meta)
          end

          send_resp(conn, status, "")
        end)
      end

      transport.("/mcp/upload", 503, [])
      transport.("/mcp", 401, [{[:auth, :policy_failure], %{}}])

      transport.("/mcp", 500, [
        {[:stream, :exception], %{}},
        {[:protocol, :error], %{outcome: -32603}}
      ])

      transport.("/mcp", 500, [{[:protocol, :error], %{outcome: -32800}}])
      transport.("/mcp", 200, [])

      [upload, auth, delivery, cancelled, clean] = spans = await_spans(5)
      assert upload.attributes["mcp.outcome"] == "server_error"
      assert auth.attributes["mcp.outcome"] == "auth_failure"
      assert delivery.attributes["mcp.outcome"] == "delivery_failed"
      assert cancelled.attributes["mcp.outcome"] == "cancelled"
      assert clean.attributes["mcp.outcome"] == "ok"
      refute Map.has_key?(clean.attributes, "mcp.protocol.error_code")
      assert Monitoring.context(build_conn()) == %{}
      server_issue = assert_issue(upload, "server_error", %{})
      auth_issue = assert_issue(auth, "auth_failure", %{})
      assert_private([spans, server_issue, auth_issue], [])
      refute_received {:mcp_issue, _}
    end

    test "escaping failures preserve the exception and clear request state without a second report" do
      conn = Plug.Test.conn("PRIVATE-VERB", "/mcp?private-query")

      assert_raise RuntimeError, "private-dispatch-error", fn ->
        Monitoring.http(conn, fn _ -> raise "private-dispatch-error" end)
      end

      assert Monitoring.context(conn) == %{}
      [span] = await_spans(1)
      assert span.name == "OTHER /mcp"
      assert span.attributes["mcp.outcome"] == "exception"
      assert_private([span], ["PRIVATE-VERB", "private-query", "private-dispatch-error"])
      refute_received {:mcp_issue, _}
    end

    test "caught handler errors report only safe frames once on the HTTP trace" do
      scope = user_scope_fixture()
      token = grant(scope, "read")
      [connection] = MCP.connections(scope)

      register_handler("raise_error", fn _ctx ->
        seed_context()
        :erlang.error(RuntimeError.exception("private-exception"), ["private-argument"])
      end)

      assert %{"error" => %{"code" => -32603}} =
               rpc(token, "tools/call", %{"name" => "raise_error", "arguments" => %{}})
               |> json_response(500)

      [http, tool] = await_spans(2)
      assert http.attributes["mcp.outcome"] == "internal_error"
      assert http.attributes["mcp.protocol.error_code"] == -32603
      assert tool.attributes["mcp.outcome"] == "exception"
      assert tool.parent_span_id == http.span_id
      assert tool.trace_id == http.trace_id
      issue = assert_issue(http, "handler.error", %{id: scope.user.id}, "raise_error")
      assert [%{stacktrace: %{frames: [_ | _] = frames}}] = issue.threads
      assert Enum.all?(frames, &is_nil(&1.filename))

      assert_private([http, tool, issue], [
        token,
        connection.client_id,
        connection.id,
        "private-exception",
        "private-argument"
      ])

      refute_received {:mcp_issue, _}
    end

    test "returned failures are independent of HTTP success and rate limits are trace only" do
      scope = user_scope_fixture()
      token = grant(scope, "read")

      for {code, outcome} <- [rate_limited: "rate_limited", storage_unavailable: "failure"] do
        name = Atom.to_string(code)

        register_handler(name, fn ctx ->
          {:error, ^code} = Monitoring.result({:error, code})

          {:ok,
           Server.Result.tool_from_context(Server.Content.text(name), ctx,
             is_error: true,
             structured_content: %{"error" => name}
           )}
        end)

        assert %{"error" => ^name} = call(token, name, %{})
        [http, tool] = await_spans(2)
        assert_tool(http, tool, scope, name, false, outcome, name)
        if outcome == "failure", do: assert_issue(tool, name, %{id: scope.user.id}, name)
        refute_received {:mcp_issue, _}
      end
    end

    test "a killed worker leaves an attributed, completed timeout and one issue" do
      assert :ok = Monitoring.attach()
      scope = user_scope_fixture()
      grant(scope, "read")
      [connection] = MCP.connections(scope)
      {:ok, principal} = MCP.OAuth.load("mcp_" <> connection.id)

      register_handler("blocked", fn _ctx ->
        receive do
          :unblock -> :ok
        end
      end)

      conn = Plug.Test.conn(:post, "/mcp") |> assign(:attesto_mcp_principal, principal)

      Monitoring.http(conn, fn conn ->
        assert %{"error" => %{"code" => -32603}} =
                 Server.Test.call_tool(MCP, "blocked", %{},
                   principal: principal,
                   host_context: Monitoring.context(conn),
                   scopes: ["ledger:read"],
                   timeout: 100
                 )

        send_resp(conn, 500, "")
      end)

      [http] = await_spans(1)
      assert http.end_time > http.start_time
      assert http.attributes["mcp.outcome"] == "timeout"
      assert http.attributes["mcp.tool.name"] == "blocked"
      assert http.attributes["user.id"] == to_string(scope.user.id)
      issue = assert_issue(http, "timeout", %{id: scope.user.id})
      assert_private([http, issue], [connection.id, connection.client_id])
      refute_received {:mcp_issue, _}
    end
  end

  defp assert_tool(http, tool, scope, name, write?, outcome, code \\ nil) do
    id = to_string(scope.user.id)
    assert http.kind == :server
    assert http.name == "POST /mcp"

    assert http.attributes == %{
             "http.request.method" => "POST",
             "url.path" => "/mcp",
             "http.response.status_code" => 200,
             "mcp.method" => "tools/call",
             "mcp.outcome" => "ok",
             "mcp.auth.outcome" => "ok",
             "mcp.tool.name" => name,
             "user.id" => id
           }

    assert tool.kind == :internal
    assert tool.name == "mcp.tools.call " <> name
    assert tool.trace_id == http.trace_id
    assert tool.parent_span_id == http.span_id
    assert http.start_time <= tool.start_time
    assert tool.start_time < tool.end_time
    assert tool.end_time <= http.end_time

    attrs = %{
      "mcp.tool.name" => name,
      "mcp.method" => "tools/call",
      "mcp.write" => write?,
      "mcp.outcome" => outcome,
      "user.id" => id
    }

    assert tool.attributes == if(code, do: Map.put(attrs, "mcp.error_code", code), else: attrs)
  end

  defp register_handler(name, handler) do
    definitions = MCP.Tools.definitions()

    on_exit(:restore_catalog, fn ->
      original = for {tool, definition} <- definitions, do: {:tool, tool, definition}
      :ok = Server.replace_catalog(MCP, original)
    end)

    {_, base} = List.keyfind(definitions, "get_bank_sync_status", 0)

    wrapped = fn _, ctx ->
      Monitoring.tool(name, ctx.principal.user_id, false, fn -> handler.(ctx) end)
    end

    :ok = Server.register_tool(MCP, name, %{base | handler: wrapped})
  end

  defp assert_issue(span, reason, user, tool \\ nil) do
    assert_receive {:mcp_issue, issue}
    assert issue.level == :error
    assert issue.message.formatted == "MCP failure: " <> reason
    assert issue.fingerprint == ["mcp", reason, tool || "transport"]
    tags = %{"component" => "mcp", "mcp.failure" => reason}
    assert issue.tags == if(tool, do: Map.put(tags, "mcp.tool.name", tool), else: tags)
    assert issue.user == user
    assert issue.request == %Sentry.Interfaces.Request{}
    assert issue.extra == %{}
    assert issue.attachments == []
    assert issue.breadcrumbs == []
    assert issue.original_exception == nil
    assert issue.contexts.trace.trace_id == hex_id(span.trace_id, 32)
    assert issue.contexts.trace.span_id == hex_id(span.span_id, 16)
    issue
  end

  defp hex_id(id, width),
    do: id |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(width, "0")

  defp seed_context do
    Sentry.Context.set_user_context(%{id: -123, email: "private-context-email"})
    Sentry.Context.set_request_context(%{url: "https://example.org/?private-context-token"})
    Sentry.Context.set_tags_context(%{"private-context-tag" => "stale"})
    Sentry.Context.set_extra_context(%{sql: "private-context-sql"})
    Sentry.Context.add_breadcrumb(%{message: "private-context-breadcrumb"})

    Sentry.Context.add_attachment(%Sentry.Attachment{
      filename: "old.pdf",
      data: "private-context-pdf"
    })
  end

  defp assert_private(records, secrets) do
    exported = everything(records)
    for secret <- ["private-context-" | secrets], do: refute(exported =~ secret)
  end

  test "read permission is narrow, scoped and supports matching, searches and totals" do
    scope = user_scope_fixture()
    t = transaction_fixture(scope, %{description: "ΠΛΗΡΩΜΗ"})
    i = invoice_fixture(scope)
    other = transaction_fixture(user_scope_fixture())
    statement_fixture(scope)
    token = grant(scope, "read")
    assert length(tools(token)) == 10

    %{"version" => version} = call(token, "get_transaction", %{transaction_id: t.id})
    [connection] = MCP.connections(scope)

    assert {:error, :forbidden} =
             MCP.Operations.call(
               %{id: connection.id, user_id: scope.user.id, client_id: connection.client_id},
               ["ledger:write"],
               "mark_no_invoice",
               %{
                 "transaction_id" => t.id,
                 "version" => version,
                 "note" => "Tax",
                 "idempotency_key" => Ecto.UUID.generate()
               },
               true
             )

    refute IkeEmails.Banking.get_transaction!(scope, t.id).no_invoice

    assert %{"error" => "not_found"} = call(token, "get_transaction", %{transaction_id: other.id})
    assert %{"id" => id, "version" => _} = call(token, "get_transaction", %{transaction_id: t.id})
    assert id == t.id

    assert %{"transactions" => [_]} =
             call(token, "search_transactions", %{search: "πληρωμη", min_cents: 19_344})

    assert %{"net_cents" => -19_344} = call(token, "transaction_totals", %{})

    assert %{"items" => [_]} =
             call(token, "search_invoices", %{matched: false, currency: "EUR", max_cents: 19_344})

    refute Map.has_key?(call(token, "get_invoice", %{invoice_id: i.id}), "file_key")

    assert %{"statement_available" => true, "missing" => 1} =
             call(token, "get_month_summary", %{month: "2026-10"})

    assert %{"items" => [_]} = call(token, "list_statements", %{})
    assert %{"running" => false} = call(token, "get_bank_sync_status", %{})
  end

  test "a match requires a candidate and remains pending until explicitly approved" do
    s = user_scope_fixture()
    t = transaction_fixture(s)
    i = invoice_fixture(s)
    token = grant(s, "prepare")
    assert length(tools(token)) == 15

    %{"candidates" => [%{"candidate" => ref}], "version" => v} =
      call(token, "find_matching_invoices", %{transaction_id: t.id})

    params = %{
      transaction_id: t.id,
      version: v,
      candidate: ref,
      rationale: "Same supplier",
      idempotency_key: "match-1"
    }

    assert %{"error" => "invalid_candidate"} =
             edit(token, "propose_invoice_match", %{params | candidate: "bad"})

    assert %{"proposal_id" => id} = edit(token, "propose_invoice_match", params)
    assert %{"proposal_id" => ^id} = edit(token, "propose_invoice_match", params)

    assert %{"error" => "key_reused"} =
             edit(token, "propose_invoice_match", %{params | rationale: "changed"})

    %{"items" => [%{"version" => pv}]} = call(token, "list_proposals", %{month: "2026-10"})
    [connection] = MCP.connections(s)

    assert {:error, :forbidden} =
             MCP.Operations.call(
               %{id: connection.id, user_id: s.user.id, client_id: connection.client_id},
               ["ledger:write"],
               "approve_proposal",
               %{
                 "proposal_id" => id,
                 "version" => pv,
                 "idempotency_key" => Ecto.UUID.generate()
               },
               true
             )

    assert IkeEmails.Banking.get_transaction!(s, t.id).invoices == []

    assert %{"items" => [%{"version" => pv, "source" => "Codex"}]} =
             call(token, "list_proposals", %{month: "2026-10"})

    assert IkeEmails.Banking.get_transaction!(s, t.id).invoices == []
    writer = grant(s, "write")
    assert length(tools(writer)) == 23

    {:ok, _} = IkeEmails.Invoicing.update_invoice(s, i, %{"notes" => "Rechecked in browser"})

    assert %{"error" => "stale_version"} =
             edit(writer, "approve_proposal", %{proposal_id: id, version: pv})

    %{"items" => [%{"version" => fresh}]} = call(writer, "list_proposals", %{month: "2026-10"})

    assert %{"proposal_id" => ^id} =
             edit(writer, "approve_proposal", %{proposal_id: id, version: fresh})

    assert Enum.map(IkeEmails.Banking.get_transaction!(s, t.id).invoices, & &1.id) == [i.id]
  end

  test "single-use PDF upload, review, edit and finalize" do
    s = user_scope_fixture()
    token = grant(s, "write")
    fields = %{amount_cents: 1234, currency: "EUR", date: "2026-10-12", issuer_name: "Supplier"}

    assert %{"draft_id" => id} =
             ticket =
             edit(token, "prepare_invoice_upload", %{filename: "test.pdf", fields: fields})

    assert upload(ticket, "invalid").status == 422
    pdf = pdf_fixture()
    assert upload(ticket, pdf).status == 200
    assert upload(ticket, pdf).status == 403

    assert %{"items" => [%{"id" => ^id, "version" => v}]} =
             call(token, "list_invoice_drafts", %{})

    assert %{"version" => v2} =
             edit(token, "update_invoice_draft", %{
               draft_id: id,
               version: v,
               fields: %{number: "A"}
             })

    refute v == v2

    assert %{"error" => "stale_version"} =
             edit(token, "finalize_invoice_draft", %{draft_id: id, version: v})

    args = %{draft_id: id, version: v2, idempotency_key: "finalize"}
    assert %{"invoice_id" => iid} = edit(token, "finalize_invoice_draft", args)
    assert %{"invoice_id" => ^iid} = edit(token, "finalize_invoice_draft", args)
    assert %{"number" => "A", "version" => iv} = call(token, "get_invoice", %{invoice_id: iid})

    assert %{"invoice_id" => ^iid} =
             edit(token, "update_invoice", %{invoice_id: iid, version: iv, fields: %{number: "B"}})

    assert %{"error" => "stale_version"} =
             edit(token, "update_invoice", %{invoice_id: iid, version: iv, fields: %{number: "C"}})

    assert [%{number: "B", amount_cents: 1234}] = IkeEmails.Invoicing.list_invoices(s)
    ticket2 = edit(token, "prepare_invoice_upload", %{filename: "test.pdf", fields: fields})
    assert upload(ticket2, pdf).status == 409
    MCP.Drafts.clean()
  end

  defp refresh(client, token) do
    post_form("/oauth/token", %{
      client_id: client,
      grant_type: "refresh_token",
      refresh_token: token,
      resource: @resource
    })
  end

  defp rotate(client, original) do
    assert is_binary(original) and original != ""

    assert %{"access_token" => access, "refresh_token" => next} =
             refresh(client, original) |> json_response(200)

    refute next == original
    {access, next}
  end

  defp assert_read_rotation(client, original) do
    {access, next} = rotate(client, original)
    names = tools(access)
    assert "get_bank_sync_status" in names
    refute "prepare_invoice_upload" in names
    refute "update_invoice" in names

    assert refresh(client, original).status == 400
    assert IkeEmails.Repo.aggregate(AttestoPhoenix.Schema.RefreshFamilyRevocation, :count) == 1
    assert rpc(access, "tools/list").status == 401
    assert refresh(client, next).status == 400
  end

  test "refresh rotation, reuse detection and invalidation" do
    {client, token} = tokens(user_fixture(), "ledger:read")
    assert_read_rotation(client, token["refresh_token"])
  end

  defp discovered_tokens(scope, level) do
    scopes = discovered_scopes()
    tokens(scope.user, level, registration: %{scope: scopes}, scope: scopes)
  end

  defp assert_lifetime(connection, start, seconds) do
    assert DateTime.diff(connection.expires_at, start) >= seconds
    assert DateTime.diff(connection.expires_at, MCP.now()) <= seconds
  end

  test "a refresh client using only discovered scopes can renew narrowed read access" do
    s = user_scope_fixture()
    start = MCP.now()
    {client, token} = discovered_tokens(s, "ledger:read")
    assert token["expires_in"] == 900
    assert token["scope"] == "ledger:read"
    assert [%{scopes: ["ledger:read"], refresh_active: true} = c] = MCP.connections(s)
    assert_lifetime(c, start, 90 * 86400)
    assert_read_rotation(client, token["refresh_token"])
  end

  test "revoking a renewed prepare grant disables uploads and updates Settings", %{conn: conn} do
    import Phoenix.LiveViewTest
    s = user_scope_fixture()
    {client, token} = discovered_tokens(s, "ledger:prepare")
    {access, next} = rotate(client, token["refresh_token"])
    names = tools(access)
    assert "prepare_invoice_upload" in names
    refute "update_invoice" in names

    ticket =
      edit(access, "prepare_invoice_upload", %{filename: "test.pdf", fields: %{number: "A"}})

    assert post_form("/oauth/revoke", %{
             client_id: client,
             token: next,
             token_type_hint: "refresh_token"
           }).status == 200

    assert rpc(access, "tools/list").status == 401
    assert upload(ticket, pdf_fixture()).status == 403
    [c] = MCP.connections(s)
    {:ok, view, _} = conn |> log_in_user(s.user) |> live("/settings")
    assert has_element?(view, "#connections-#{c.id}", "No active session")
  end

  test "a refresh client can renew password-approved editing with discovered scopes" do
    {client, token} = discovered_tokens(user_scope_fixture(), "ledger:write")
    {access, _next} = rotate(client, token["refresh_token"])
    assert "update_invoice" in tools(access)
  end

  test "without either renewal signal a read connection lasts only 15 minutes" do
    for grants <- [nil, ["authorization_code"]] do
      s = user_scope_fixture()
      start = MCP.now()

      {_, token} =
        tokens(s.user, "ledger:read",
          registration: %{grant_types: grants},
          scope: "ledger:read",
          duration: "15 minutes"
        )

      refute Map.has_key?(token, "refresh_token")
      assert "get_bank_sync_status" in tools(token["access_token"])
      assert [%{refresh_active: false} = c] = MCP.connections(s)
      assert_lifetime(c, start, 900)
    end
  end

  test "omitted authorization scope defaults to renewable read for refresh clients" do
    {client, token} = tokens(user_fixture(), "ledger:read", scope: nil)
    assert token["scope"] == "ledger:read"
    assert_read_rotation(client, token["refresh_token"])
  end

  test "explicit offline access still renews without a registration signal" do
    for scopes <- ["ledger:read offline_access", @scopes] do
      {client, token} =
        tokens(user_fixture(), "ledger:read", registration: %{grant_types: nil}, scope: scopes)

      assert token["scope"] == "ledger:read offline_access"
      {access, _next} = rotate(client, token["refresh_token"])
      names = tools(access)
      assert "get_bank_sync_status" in names
      refute "prepare_invoice_upload" in names
    end
  end

  test "local changes require fresh versions across the browser and two assistants" do
    s = user_scope_fixture()
    t = transaction_fixture(s)
    i = invoice_fixture(s)
    other = invoice_fixture(user_scope_fixture())
    writer = grant(s, "write")
    tx = fn -> call(writer, "get_transaction", %{transaction_id: t.id})["version"] end
    iv = fn -> call(writer, "get_invoice", %{invoice_id: i.id})["version"] end
    link = %{transaction_id: t.id, version: tx.(), invoice_id: i.id, invoice_version: iv.()}

    assert %{"error" => "not_found"} =
             edit(writer, "attach_invoice", %{link | invoice_id: other.id})

    assert %{"invoice_id" => _} = edit(writer, "attach_invoice", link)
    assert %{"error" => "stale_version"} = edit(writer, "detach_invoice", link)

    assert %{"invoice_id" => _} =
             edit(writer, "detach_invoice", %{link | version: tx.(), invoice_version: iv.()})

    assert %{"transaction_id" => _} =
             edit(writer, "mark_no_invoice", %{transaction_id: t.id, version: tx.(), note: "Tax"})

    assert IkeEmails.Banking.get_transaction!(s, t.id).no_invoice

    assert %{"transaction_id" => _} =
             edit(writer, "clear_no_invoice", %{transaction_id: t.id, version: tx.()})

    refute IkeEmails.Banking.get_transaction!(s, t.id).no_invoice
    params = %{transaction_id: t.id, version: tx.(), note: "Fee", rationale: "Bank fee"}
    assert %{"proposal_id" => pid} = edit(writer, "propose_no_invoice", params)
    assert {:ok, %{proposed: 0}} = IkeEmails.MonthClose.run(s, ~D[2026-10-01])
    assert IkeEmails.MonthClose.get_proposal(s, pid)

    assert %{"error" => "conflict"} =
             edit(writer, "propose_no_invoice", %{params | version: tx.()})

    %{"proposal" => %{"version" => pv}} = call(writer, "get_transaction", %{transaction_id: t.id})

    assert %{"proposal_id" => ^pid} =
             edit(writer, "reject_proposal", %{proposal_id: pid, version: pv})

    refute IkeEmails.MonthClose.get_proposal(s, pid)
  end

  test "browser review and disconnection are owner-only", %{conn: conn} do
    import Phoenix.LiveViewTest
    s = user_scope_fixture()
    token = grant(s, "prepare")

    params = %{
      filename: "invoice.pdf",
      fields: %{amount_cents: 349, currency: "EUR", date: "2026-01-02", issuer_name: "Supplier"}
    }

    %{"draft_id" => id} = ticket = edit(token, "prepare_invoice_upload", params)
    assert upload(ticket, pdf_fixture()).status == 200
    [c] = MCP.connections(s)
    other = user_scope_fixture()
    assert MCP.revoke(other, c.id) == :error
    assert MCP.activity(other, 1) == []
    assert MCP.Drafts.awaiting(other) == []

    assert build_conn()
           |> log_in_user(other.user)
           |> get("/invoices/drafts/#{id}/pdf")
           |> response(404)

    conn = log_in_user(conn, s.user)
    {:ok, view, _} = live(conn, "/invoices")
    assert has_element?(view, "#drafts-#{id}")
    view |> element("#drafts-#{id}") |> render_click()
    assert has_element?(view, "#draft-pdf")
    view |> form("#draft-form", invoice: %{number: "OK"}) |> render_submit()
    assert [%{number: "OK"}] = IkeEmails.Invoicing.list_invoices(s)
    refute has_element?(view, "#pending-invoices")
    pending = edit(token, "prepare_invoice_upload", params)
    {:ok, settings, _} = live(conn, "/settings")

    assert has_element?(
             settings,
             "#claude-desktop-setup a[href='https://claude.ai/customize/connectors']"
           )

    assert has_element?(settings, "#connections-#{c.id}")
    assert has_element?(settings, "#assistant-activity a")
    settings |> element("#revoke-#{c.id}") |> render_click()
    refute has_element?(settings, "#revoke-#{c.id}")
    assert upload(pending, pdf_fixture()).status == 403
    assert rpc(token, "tools/list").status == 401
  end

  test "consent preserves the browser origin and displays rejected requests as text" do
    scope = user_scope_fixture()
    {conn, view, _, _} = consent_request(scope.user)
    assert get_resp_header(conn, "referrer-policy") == ["strict-origin"]

    rejected =
      conn
      |> recycle()
      |> https()
      |> put_req_header("origin", "null")
      |> post(@origin <> "/oauth/consent", %{
        "view" => view,
        "level" => "ledger:read",
        "decision" => "allow"
      })

    assert text_response(rejected, 400) =~ "Restart the connection"
    assert MCP.connections(scope) == []
  end

  test "a failed password check and denied consent never create a grant" do
    for redirect <- [@redirect, @claude] do
      assert_denied_consent(redirect)
    end
  end

  defp assert_denied_consent(redirect) do
    s = user_scope_fixture()
    {conn, view, _, _} = consent_request(s.user, redirect: redirect)

    params = %{
      "view" => view,
      "level" => "ledger:write",
      "decision" => "allow",
      "password" => "invalid"
    }

    failed =
      conn
      |> recycle()
      |> https()
      |> put_req_header("origin", @origin)
      |> post(@origin <> "/oauth/consent", params)

    assert query(failed) == %{"view" => view}
    assert MCP.connections(s) == []

    denied =
      failed
      |> recycle()
      |> https()
      |> put_req_header("origin", @origin)
      |> post(@origin <> "/oauth/consent", %{params | "decision" => "deny"})

    result = denied |> recycle() |> https() |> get(@origin <> redirected_to(denied))
    assert [^redirect, _] = String.split(redirected_to(result), "?", parts: 2)
    assert %{"error" => "access_denied", "state" => "abc"} = query(result)
    assert MCP.connections(s) == []
  end

  test "a decision stored in the old session format is denied and creates no connection" do
    scope = user_scope_fixture()
    {conn, view, _, _} = consent_request(scope.user)
    allowed = allow(conn, view, %{"level" => "ledger:read"})
    %{"resume" => resume} = query(allowed)

    result =
      allowed
      |> recycle()
      |> https()
      |> init_test_session(oauth_decision: {resume, "ledger:read"})
      |> get(@origin <> redirected_to(allowed))

    assert [@redirect, _] = String.split(redirected_to(result), "?", parts: 2)
    assert %{"error" => "access_denied", "state" => "abc"} = query(result)
    assert MCP.connections(scope) == []
  end

  test "a revoked refresh family invalidates access and in-flight upload tickets" do
    s = user_scope_fixture()

    {client, %{"access_token" => token, "refresh_token" => refresh}} =
      tokens(s.user, "ledger:prepare")

    ticket =
      edit(token, "prepare_invoice_upload", %{filename: "test.pdf", fields: %{number: "A"}})

    assert post_form("/oauth/revoke", %{
             client_id: client,
             token: refresh,
             token_type_hint: "refresh_token"
           }).status == 200

    assert rpc(token, "tools/list").status == 401
    assert upload(ticket, pdf_fixture()).status == 403
    assert [%{refresh_active: false}] = MCP.connections(s)
  end

  test "inactive grants, foreign origins, and forged identity arguments are rejected" do
    s = user_scope_fixture()
    token = grant(s, "read")

    conn =
      json(build_conn())
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("origin", "https://other.example.com")
      |> post("/mcp", "{}")

    assert conn.status == 403

    assert %{"error" => _} =
             rpc(token, "tools/call", %{
               "name" => "search_transactions",
               "arguments" => %{user_id: s.user.id}
             })
             |> json_response(200)

    [c] = MCP.connections(s)
    IkeEmails.Repo.update!(Ecto.Changeset.change(c, expires_at: DateTime.add(MCP.now(), -1)))
    assert rpc(token, "tools/list").status == 401
  end

  test "disabling MCP hides the UI and endpoints, including discovery", %{conn: conn} do
    import Phoenix.LiveViewTest
    collect_spans(%{})
    scope = user_scope_fixture()
    origin = MCP.origin()
    on_exit(fn -> Application.put_env(:ike_emails, :mcp_origin, origin) end)
    Application.delete_env(:ike_emails, :mcp_origin)
    assert MCP.children() == []
    assert register(@redirect).status == 404
    assert register(@claude).status == 404
    assert rpc("no", "tools/list").status == 404
    assert put(json(build_conn()), "/mcp/upload", "").status == 404

    for path <- [
          "/.well-known/oauth-authorization-server",
          "/.well-known/oauth-protected-resource/mcp",
          "/.well-known/jwks.json",
          "/oauth/authorize"
        ] do
      assert get(build_conn(), path).status == 404
    end

    {:ok, view, _} = conn |> log_in_user(scope.user) |> live("/settings")
    refute has_element?(view, "#connected-assistants")
    refute has_element?(view, "#claude-desktop-setup")
    refute_receive {:span, _}
  end

  test "authorization codes are bound to PKCE, the resource, and a single redemption" do
    user = user_fixture()
    params = code_params(user, "ledger:read")
    wrong = %{params | code_verifier: String.duplicate("x", 64)}
    assert post_form("/oauth/token", wrong).status == 400
    params = code_params(user, "ledger:read")
    foreign = %{params | resource: "https://other.example.com/mcp"}
    assert post_form("/oauth/token", foreign).status == 400
    params = code_params(user, "ledger:read")
    assert post_form("/oauth/token", params).status == 200
    assert post_form("/oauth/token", params).status == 400
  end

  test "browser review shows who proposed the change and a stale approval cannot override rejection",
       %{conn: conn} do
    import Phoenix.LiveViewTest
    s = user_scope_fixture()
    t = transaction_fixture(s)
    token = grant(s, "prepare")
    %{"version" => version} = call(token, "get_transaction", %{transaction_id: t.id})

    %{"proposal_id" => pid} =
      edit(token, "propose_no_invoice", %{
        transaction_id: t.id,
        version: version,
        note: "Fee",
        rationale: "Bank fee"
      })

    proposal = IkeEmails.MonthClose.get_proposal(s, pid)
    {:ok, view, _} = conn |> log_in_user(s.user) |> live("/?month=2026-10")
    assert has_element?(view, "#source-#{pid}", "Codex")
    view |> element("#reject-proposal-#{pid}") |> render_click()
    refute has_element?(view, "#source-#{pid}")
    assert {:error, :stale_proposal} = IkeEmails.MonthClose.approve(s, proposal)
    refute IkeEmails.Banking.get_transaction!(s, t.id).no_invoice
  end

  test "expired uploads are inaccessible and the sweep removes temporary data" do
    s = user_scope_fixture()
    token = grant(s, "prepare")

    ticket =
      edit(token, "prepare_invoice_upload", %{filename: "test.pdf", fields: %{number: "A"}})

    draft = IkeEmails.Repo.get!(MCP.Draft, ticket["draft_id"])

    IkeEmails.Repo.update!(
      Ecto.Changeset.change(draft, upload_until: DateTime.add(MCP.now(), -1))
    )

    assert upload(ticket, pdf_fixture()).status == 403
    MCP.Drafts.clean()
    refute IkeEmails.Repo.get(MCP.Draft, draft.id)
  end

  test "a session negotiated by a native client stays bound to its grant" do
    collect_spans(%{})
    s = user_scope_fixture()
    read = grant(s, "read")
    write = grant(s, "write")

    request = fn bearer ->
      json(build_conn())
      |> put_req_header("authorization", "Bearer " <> bearer)
      |> put_req_header("accept", "application/json, text/event-stream")
    end

    init =
      post(
        request.(read),
        "/mcp",
        Jason.encode!(%{
          jsonrpc: "2.0",
          method: "initialize",
          id: 1,
          params: %{
            protocolVersion: "2025-11-25",
            capabilities: %{},
            clientInfo: %{name: "native", version: "1"}
          }
        })
      )

    assert %{"result" => %{"protocolVersion" => "2025-11-25"}} = json_response(init, 200)
    [session] = get_resp_header(init, "mcp-session-id")

    send_rpc = fn bearer, message ->
      request.(bearer)
      |> put_req_header("mcp-session-id", session)
      |> put_req_header("mcp-protocol-version", "2025-11-25")
      |> post("/mcp", Jason.encode!(Map.put(message, :jsonrpc, "2.0")))
    end

    assert send_rpc.(read, %{method: "notifications/initialized"}).status == 202
    list = %{method: "tools/list", id: 2, params: %{}}
    assert %{"result" => %{"tools" => tools}} = send_rpc.(read, list) |> json_response(200)
    assert length(tools) == 10
    assert send_rpc.(write, list).status == 404

    [init, notification, catalog, refused] = spans = await_spans(4)

    assert Enum.map(
             [init, notification, catalog, refused],
             & &1.attributes["http.response.status_code"]
           ) == [200, 202, 200, 404]

    assert Enum.all?(spans, &(&1.name == "POST /mcp" and &1.kind == :server))
    assert_private(spans, [session, read, write])
  end
end
