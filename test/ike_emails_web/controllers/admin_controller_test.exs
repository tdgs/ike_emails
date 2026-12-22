defmodule IkeEmailsWeb.AdminControllerTest do
  use IkeEmailsWeb.ConnCase, async: true

  import IkeEmails.Fixtures

  alias IkeEmails.Accounts
  alias IkeEmails.Accounts.UserInvitation
  alias IkeEmails.Repo

  setup do
    {:ok, admin} = Accounts.promote_admin(user_fixture().email)
    %{admin: admin}
  end

  defp document(conn, status \\ 200),
    do: conn |> html_response(status) |> LazyHTML.from_fragment()

  defp has_selector?(document, selector), do: LazyHTML.query(document, selector) |> Enum.any?()

  defp assert_private(conn) do
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert get_resp_header(conn, "referrer-policy") == ["strict-origin"]
  end

  describe "admin access" do
    test "checks authentication and current privileges on every route", %{
      conn: conn,
      admin: admin
    } do
      user = user_fixture()
      target = user_fixture()
      expired = log_in_user(conn, admin) |> put_session(:logged_in_at, 0)
      forged = %{"actor_id" => admin.id, "roles" => ["admin"]}
      invite = Map.put(forged, "user", %{"email" => "pending@example.com", "roles" => ["admin"]})
      grant = Map.put(forged, "decision", "grant")

      for {session, destination} <- [
            {conn, ~p"/login"},
            {expired, ~p"/login"},
            {log_in_user(conn, user), ~p"/"}
          ] do
        page = get(session, ~p"/admin")

        for response <- [
              page,
              post(session, ~p"/admin/users", invite),
              post(session, ~p"/admin/users/#{target.id}/admin", grant)
            ] do
          assert redirected_to(response) == destination

          if destination == ~p"/" do
            assert Phoenix.Flash.get(response.assigns.flash, :error) == "Admin access required."
          end
        end

        if destination == ~p"/login" do
          assert get_session(page, :user_return_to) == ~p"/admin"
        end
      end

      refute Repo.exists?(UserInvitation)
      assert Accounts.get_user(target.id).roles == [:user]
    end

    test "only admins see the navigation link", %{conn: conn, admin: admin} do
      login = conn |> get(~p"/login") |> document()
      regular = conn |> log_in_user(user_fixture()) |> get(~p"/") |> document()
      home = conn |> log_in_user(admin) |> get(~p"/") |> document()

      refute has_selector?(login, "#nav-admin")
      refute has_selector?(regular, "#nav-admin")
      assert has_selector?(home, "#nav-admin[href='/admin']:not([data-phx-link])")
      refute has_selector?(home, "#nav-admin[aria-current='page']")
    end
  end

  describe "creating a user" do
    test "asks only for email and offers no role changes for self or pending users", %{
      conn: conn,
      admin: admin
    } do
      {:ok, invitation} = Accounts.invite_user(user_scope_fixture(admin), "pending@example.com")
      conn = conn |> log_in_user(admin) |> get(~p"/admin")
      assert_private(conn)
      doc = document(conn)
      assert has_selector?(doc, "#nav-admin[aria-current='page']")
      form = LazyHTML.query(doc, "form#admin-user-form[action='/admin/users'][method='post']")

      fields = LazyHTML.query(form, "[name]:not([name='_csrf_token'])")
      assert LazyHTML.attribute(fields, "name") == ["user[email]"]

      assert has_selector?(form, "#admin-user-email[type='email'][required][maxlength='160']")
      assert has_selector?(form, "button#admin-create-user")
      users = LazyHTML.query(doc, "#admin-users")
      assert users |> LazyHTML.query("#admin-user-#{admin.id}") |> LazyHTML.text() =~ "You"
      refute LazyHTML.text(users) =~ invitation.email
      refute has_selector?(users, "form")
    end

    test "shows email errors instead of a link for invalid, missing or taken addresses", %{
      conn: conn,
      admin: admin
    } do
      conn = log_in_user(conn, admin)

      for {params, message} <- [
            {%{"user" => %{"email" => "bad address"}}, "must have the @ sign and no spaces"},
            {%{}, "can't be blank"},
            {%{"user" => "not a form"}, "can't be blank"},
            {%{"user" => %{"email" => String.upcase(admin.email)}}, "has already been taken"}
          ] do
        response = post(conn, ~p"/admin/users", params)
        assert_private(response)
        doc = document(response, 422)
        assert has_selector?(doc, "#admin-user-form #admin-user-email")
        assert doc |> LazyHTML.query("#admin-user-form") |> LazyHTML.text() =~ message
        assert has_selector?(doc, "#admin-user-#{admin.id}")
        refute has_selector?(doc, "#setup-link")
      end

      refute Repo.exists?(UserInvitation)
    end

    test "returns a private fragment link on the configured origin without switching sessions", %{
      conn: conn,
      admin: admin
    } do
      params = %{
        "user" => %{
          "email" => " New@Example.COM ",
          "password" => valid_user_password(),
          "roles" => ["admin"]
        }
      }

      conn =
        %{conn | host: "untrusted.example.org"}
        |> log_in_user(admin)
        |> post(~p"/admin/users", params)

      assert_private(conn)
      doc = document(conn)
      assert LazyHTML.text(doc) =~ "new@example.com"
      assert has_selector?(doc, "button#copy-setup-link")
      assert has_selector?(doc, "#copy-status[aria-live]")
      refute has_selector?(doc, "form #setup-link")
      [link] = doc |> LazyHTML.query("input#setup-link[readonly]") |> LazyHTML.attribute("value")
      [url, token] = String.split(link, "#")
      assert url == IkeEmailsWeb.Endpoint.url() <> ~p"/setup"
      assert Accounts.invitation_email(token) == {:ok, "new@example.com"}
      assert get_session(conn, :user_id) == admin.id
      refute :erlang.term_to_binary(get_session(conn)) =~ token
      refute inspect(conn.assigns.flash) =~ token
    end
  end

  describe "pending invites" do
    test "shows an empty state without invitations", %{conn: conn, admin: admin} do
      doc = conn |> log_in_user(admin) |> get(~p"/admin") |> document()
      assert has_selector?(doc, "#admin-invitations #admin-invitations-empty")
    end

    test "shows the address and expiry but not the token, also after a form error", %{
      conn: conn,
      admin: admin
    } do
      {:ok, %{email: email, token: token, expires_at: expiry}} =
        Accounts.invite_user(user_scope_fixture(admin), "pending@example.com")

      row =
        "#admin-invitations #admin-invitation-#{Repo.get_by!(UserInvitation, email: email).id}"

      conn = log_in_user(conn, admin)

      page = get(conn, ~p"/admin")
      doc = document(page)
      assert doc |> LazyHTML.query(row) |> LazyHTML.text() =~ email
      assert has_selector?(doc, "#{row} time[datetime='#{DateTime.to_iso8601(expiry)}']")
      refute has_selector?(doc, "#admin-invitations-empty")
      refute page.resp_body =~ token

      invalid = post(conn, ~p"/admin/users", %{"user" => %{"email" => "bad address"}})
      assert invalid |> document(422) |> has_selector?(row)
    end
  end

  describe "changing admin access" do
    test "grants and revokes access immediately, including for previously opened forms", %{
      conn: conn,
      admin: admin
    } do
      user = user_fixture()
      actor = log_in_user(conn, admin)
      credentials = %{"email" => user.email, "password" => valid_user_password()}
      session = post(conn, ~p"/login", %{"user" => credentials})
      assert redirected_to(session) == ~p"/"
      path = ~p"/admin/users/#{user.id}/admin"
      doc = actor |> get(~p"/admin") |> document()
      form = LazyHTML.query(doc, "#admin-role-form-#{user.id}[action='#{path}'][method='post']")
      grant = LazyHTML.query(form, "#grant-admin-#{user.id}[name='decision'][value='grant']")
      assert LazyHTML.attribute(grant, "data-confirm") == ["Grant admin access to #{user.email}?"]

      granted = post(actor, path, %{"decision" => "grant", "return_to" => "https://example.com"})
      assert redirected_to(granted) == ~p"/admin?page=1"

      assert Phoenix.Flash.get(granted.assigns.flash, :info) ==
               "Admin access granted to #{user.email}."

      doc = actor |> get(~p"/admin") |> document()
      row = LazyHTML.query(doc, "#admin-user-#{user.id}")
      labels = row |> LazyHTML.query("*") |> Enum.map(&String.trim(LazyHTML.text(&1)))
      assert "user" in labels
      assert "admin" in labels
      refute has_selector?(row, "#grant-admin-#{user.id}")
      revoke = LazyHTML.query(row, "#revoke-admin-#{user.id}[name='decision'][value='revoke']")

      assert LazyHTML.attribute(revoke, "data-confirm") == [
               "Revoke admin access for #{user.email}?"
             ]

      opened = session |> recycle() |> get(~p"/admin")
      stale = document(opened)
      assert has_selector?(stale, "#admin-user-form")
      assert has_selector?(stale, "#revoke-admin-#{admin.id}")

      revoked = post(actor, path, %{"decision" => "revoke"})
      assert redirected_to(revoked) == ~p"/admin?page=1"

      assert Phoenix.Flash.get(revoked.assigns.flash, :info) ==
               "Admin access revoked for #{user.email}."

      for response <- [
            get(recycle(opened), ~p"/admin"),
            post(recycle(opened), ~p"/admin/users", %{"user" => %{"email" => "late@example.com"}}),
            post(recycle(opened), ~p"/admin/users/#{admin.id}/admin", %{"decision" => "revoke"})
          ] do
        assert redirected_to(response) == ~p"/"
        assert Phoenix.Flash.get(response.assigns.flash, :error) == "Admin access required."
      end

      refute Repo.exists?(UserInvitation)
      assert Accounts.get_user(admin.id).roles == [:user, :admin]
      assert Accounts.get_user(user.id).roles == [:user]
      home = opened |> recycle() |> get(~p"/") |> document()
      assert home |> LazyHTML.query("#current-user") |> LazyHTML.text() =~ user.email
      refute has_selector?(home, "#nav-admin")
    end

    test "retains the page of the user being changed", %{conn: conn, admin: admin} do
      for _ <- 1..49, do: user_fixture()
      last = user_fixture(email: "zzz@example.com")
      conn = log_in_user(conn, admin)
      first = conn |> get(~p"/admin?page=2bad") |> document()
      assert has_selector?(first, "a[href='/admin?page=2']")
      refute has_selector?(first, "#admin-user-#{last.id}")
      second = conn |> get(~p"/admin?page=2") |> document()
      assert has_selector?(second, "a[href='/admin?page=1']")
      form = LazyHTML.query(second, "#admin-role-form-#{last.id}")
      field = LazyHTML.query(form, "input[type='hidden'][name='page']")
      [page] = LazyHTML.attribute(field, "value")
      assert page == "2"

      params = %{"decision" => "grant", "page" => page}
      response = post(conn, ~p"/admin/users/#{last.id}/admin", params)
      assert redirected_to(response) == ~p"/admin?page=2"
      updated = conn |> get(redirected_to(response)) |> document()
      assert has_selector?(updated, "#revoke-admin-#{last.id}")
    end

    test "rejects self changes and missing users, ignoring a forged body id", %{
      conn: conn,
      admin: admin
    } do
      user = user_fixture()
      conn = log_in_user(conn, admin)

      for {id, decision, message} <- [
            {admin.id, "grant", "You cannot change your own admin access."},
            {admin.id, "revoke", "You cannot change your own admin access."},
            {9_223_372_036_854_775_807, "grant", "User not found."}
          ] do
        params = %{"id" => user.id, "decision" => decision, "page" => "3", "actor_id" => user.id}
        response = post(conn, ~p"/admin/users/#{id}/admin", params)
        assert redirected_to(response) == ~p"/admin?page=3"
        assert Phoenix.Flash.get(response.assigns.flash, :error) == message
        assert Accounts.get_user(admin.id).roles == [:user, :admin]
        assert Accounts.get_user(user.id).roles == [:user]
      end
    end

    test "requires a positive bigint path id and an explicit decision in the body", %{
      conn: conn,
      admin: admin
    } do
      user = user_fixture()
      conn = log_in_user(conn, admin)
      path = ~p"/admin/users/#{user.id}/admin"

      for id <- ["0", "-1", "+#{user.id}", "#{user.id}x", "9223372036854775808"] do
        response = post(conn, ~p"/admin/users/#{id}/admin", %{"decision" => "grant"})
        assert response.status == 400
        assert response.resp_body =~ "Invalid admin role request."
      end

      for params <- [%{}, %{"decision" => "toggle"}, %{"decision" => ["grant"]}] do
        response = post(conn, path <> "?decision=grant", params)
        assert response.status == 400
        assert response.resp_body =~ "Invalid admin role request."
      end

      assert Accounts.get_user(user.id).roles == [:user]
    end
  end
end
