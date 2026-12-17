defmodule IkeEmailsWeb.MCPTest do
  use IkeEmailsWeb.ConnCase, async: false
  alias IkeEmails.MCP
  import IkeEmails.Fixtures

  @origin "https://www.example.com"
  @resource @origin <> "/mcp"
  @redirect "http://localhost:34123/callback"
  @scopes "ledger:read ledger:prepare ledger:write offline_access"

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

  defp register(redirect) do
    json(build_conn())
    |> post(
      @origin <> "/oauth/register",
      Jason.encode!(%{
        client_name: "Codex",
        redirect_uris: [redirect],
        token_endpoint_auth_method: "none",
        grant_types: ["authorization_code", "refresh_token"]
      })
    )
  end

  defp query(conn),
    do: redirected_to(conn) |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

  defp consent_request(user) do
    %{"client_id" => id} = register(@redirect) |> json_response(201)
    verifier = Base.url_encode64(:crypto.strong_rand_bytes(48), padding: false)
    challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

    params = %{
      client_id: id,
      redirect_uri: @redirect,
      scope: @scopes,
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
      |> get(@origin <> "/oauth/authorize?" <> URI.encode_query(params))

    %{"view" => view} = query(conn)
    conn = conn |> recycle() |> https() |> get(@origin <> redirected_to(conn))

    assert LazyHTML.from_document(html_response(conn, 200))
           |> LazyHTML.query("#mcp-consent")
           |> LazyHTML.to_html()
           |> byte_size() > 0

    {conn, view, id, verifier}
  end

  defp code_params(user, level) do
    {conn, view, id, verifier} = consent_request(user)

    conn =
      conn
      |> recycle()
      |> https()
      |> put_req_header("origin", @origin)
      |> post(@origin <> "/oauth/consent", %{
        "view" => view,
        "level" => level,
        "decision" => "allow",
        "password" => valid_user_password()
      })

    conn = conn |> recycle() |> https() |> get(@origin <> redirected_to(conn))
    %{"code" => code, "state" => "abc"} = query(conn)

    %{
      grant_type: "authorization_code",
      code: code,
      redirect_uri: @redirect,
      client_id: id,
      resource: @resource,
      code_verifier: verifier
    }
  end

  defp tokens(user, level) do
    params = code_params(user, level)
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

  test "discovery, registration and isolation from crawler authentication" do
    assert %{"resource" => @resource} =
             https(build_conn())
             |> get(@origin <> "/.well-known/oauth-protected-resource/mcp")
             |> json_response(200)

    assert %{"issuer" => @origin} =
             metadata =
             https(build_conn())
             |> get(@origin <> "/.well-known/oauth-authorization-server")
             |> json_response(200)

    refute Map.has_key?(metadata, "introspection_endpoint")
    refute Map.has_key?(metadata, "pushed_authorization_request_endpoint")
    assert metadata["code_challenge_methods_supported"] == ["S256"]
    assert register("https://example.org/callback").status == 400
    assert rpc(IkeEmailsWeb.ApiToken.generate(user_fixture()), "tools/list").status == 401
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

  defp upload(ticket, pdf) do
    https(build_conn())
    |> put_req_header("content-type", "application/pdf")
    |> put_req_header("authorization", "Bearer " <> ticket["upload_token"])
    |> put(ticket["upload_url"], pdf)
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

  test "refresh rotation, reuse detection and invalidation" do
    {client, token} = tokens(user_fixture(), "ledger:read")

    params = %{
      client_id: client,
      grant_type: "refresh_token",
      refresh_token: Map.fetch!(token, "refresh_token"),
      resource: @resource
    }

    assert %{"access_token" => access, "refresh_token" => next} =
             post_form("/oauth/token", params) |> json_response(200)

    refute next == params.refresh_token
    assert post_form("/oauth/token", params).status == 400
    assert IkeEmails.Repo.aggregate(AttestoPhoenix.Schema.RefreshFamilyRevocation, :count) == 1
    assert rpc(access, "tools/list").status == 401
    assert post_form("/oauth/token", %{params | refresh_token: next}).status == 400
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
    s = user_scope_fixture()
    {conn, view, _, _} = consent_request(s.user)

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
    assert %{"error" => "access_denied", "state" => "abc"} = query(result)
    assert MCP.connections(s) == []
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
    scope = user_scope_fixture()
    origin = MCP.origin()
    on_exit(fn -> Application.put_env(:ike_emails, :mcp_origin, origin) end)
    Application.delete_env(:ike_emails, :mcp_origin)
    assert MCP.children() == []
    assert register(@redirect).status == 404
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
  end
end
