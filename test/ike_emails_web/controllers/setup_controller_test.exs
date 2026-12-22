defmodule IkeEmailsWeb.SetupControllerTest do
  use IkeEmailsWeb.ConnCase, async: true

  import IkeEmails.Fixtures

  alias IkeEmails.Accounts
  alias IkeEmails.Accounts.UserInvitation
  alias IkeEmails.Repo

  @email "recipient@example.com"

  setup do
    {:ok, admin} = Accounts.promote_admin(user_fixture().email)

    result =
      build_conn()
      |> log_in_user(admin)
      |> post(~p"/admin/users", %{"user" => %{"email" => " Recipient@Example.COM "}})
      |> html_response(200)
      |> LazyHTML.from_fragment()

    [link] = result |> LazyHTML.query("#setup-link") |> LazyHTML.attribute("value")
    %URI{path: "/setup", query: nil, fragment: token} = URI.parse(link)
    %{admin: admin, token: token}
  end

  test "the landing page posts the fragment for preview without signing in", %{
    conn: conn,
    token: token
  } do
    conn = get(conn, ~p"/setup")
    landing = setup_document(conn, 200)
    assert has_selector?(landing, "#setup-landing noscript")
    assert has_selector?(landing, "#setup-preview[method=post][action='/setup/preview']")

    assert has_selector?(
             landing,
             "#setup-preview #setup-token[type=hidden][name=token][value='']"
           )

    conn = post(recycle(conn), ~p"/setup/preview", %{"token" => token})
    document = setup_document(conn, 200)
    assert LazyHTML.text(document) =~ @email
    assert has_selector?(document, "#setup-form[method=post][action='/setup']")
    assert has_selector?(document, "#setup-form #setup-submit")
    assert_password_form(document, token)
    refute get_session(conn, :user_id)
    refute inspect(get_session(conn)) =~ token
    assert Accounts.invitation_email(token) == {:ok, @email}
  end

  test "validation clears both password fields and the link still creates only the invited user",
       %{
         conn: conn,
         token: token
       } do
    conn = post(conn, ~p"/setup/preview", %{"token" => token})
    password = valid_user_password()
    too_long = String.duplicate("é", 37)

    attempts = [
      {Map.delete(params(token, password), "password_confirmation"),
       "Enter the same password twice."},
      {%{params(token, password) | "password_confirmation" => "not the same password"},
       "Enter the same password twice."},
      {params(token, "too short"), "at least 12 character"},
      {params(token, too_long), "at most 72 byte"}
    ]

    conn =
      Enum.reduce(attempts, conn, fn {fields, message}, conn ->
        conn = post(recycle(conn), ~p"/setup", fields)
        document = setup_document(conn, 422)
        assert document |> LazyHTML.query("#setup-form .text-error") |> LazyHTML.text() =~ message
        assert_password_form(document, token)
        assert Accounts.invitation_email(token) == {:ok, @email}
        conn
      end)

    forged_email = "forged@example.com"

    fields =
      Map.merge(params(token, password), %{"email" => forged_email, "roles" => ["admin"]})

    conn = post(recycle(conn), ~p"/setup", fields)
    assert redirected_to(conn) == ~p"/login"

    assert Phoenix.Flash.get(conn.assigns.flash, :info) ==
             "Account created. Log in with your new password."

    refute get_session(conn, :user_id)
    refute inspect(get_session(conn)) =~ token

    conn = login(recycle(conn), forged_email, password)
    assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Invalid email or password."
    refute get_session(conn, :user_id)

    conn = login(recycle(conn), @email, password)
    assert redirected_to(conn) == ~p"/"
    user = Accounts.get_user!(get_session(conn, :user_id))
    assert user.email == @email
    assert user.roles == [:user]
  end

  test "missing, malformed, unknown, superseded, expired and used links fail identically", %{
    conn: conn,
    admin: admin,
    token: token
  } do
    for invalid <- [nil, "", "bad", %{"nested" => token}, String.duplicate("a", 43)] do
      assert_invalid_link(conn, invalid)
    end

    scope = user_scope_fixture(admin)
    {:ok, replacement} = Accounts.invite_user(scope, @email)
    assert_invalid_link(conn, token)

    Repo.get_by!(UserInvitation, email: @email)
    |> Ecto.Changeset.change(expires_at: DateTime.utc_now(:second))
    |> Repo.update!()

    assert_invalid_link(conn, replacement.token)

    {:ok, fresh} = Accounts.invite_user(scope, @email)
    {:ok, _user} = Accounts.accept_invitation(fresh.token, valid_user_password())
    assert_invalid_link(conn, fresh.token)
  end

  test "query parameters cannot supply a missing body token", %{conn: conn, token: token} do
    preview = post(conn, ~p"/setup/preview?token=#{token}", %{})
    assert_invalid_response(preview)

    fields = Map.delete(params(token, valid_user_password()), "token")
    assert_invalid_response(post(conn, ~p"/setup?token=#{token}", fields))
    assert Accounts.invitation_email(token) == {:ok, @email}
  end

  test "a signed-in visitor cannot preview, redeem or switch identities", %{
    conn: conn,
    admin: admin,
    token: token
  } do
    conn = log_in_user(conn, admin)
    landing = get(conn, ~p"/setup")
    assert has_selector?(setup_document(landing, 200), "#setup-landing")
    preview = post(conn, ~p"/setup/preview", %{"token" => token})
    create = post(conn, ~p"/setup", params(token, valid_user_password()))

    for response <- [landing, preview, create] do
      document = setup_document(response, 200)
      assert LazyHTML.text(document) =~ "private window"
      refute LazyHTML.text(document) =~ @email
      refute has_selector?(document, "#setup-preview, #setup-form")
      assert get_session(response, :user_id) == admin.id
    end

    assert Accounts.invitation_email(token) == {:ok, @email}
  end

  defp login(conn, email, password) do
    post(conn, ~p"/login", %{"user" => %{"email" => email, "password" => password}})
  end

  defp params(token, password) do
    %{"token" => token, "password" => password, "password_confirmation" => password}
  end

  defp setup_document(conn, status) do
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert get_resp_header(conn, "referrer-policy") == ["strict-origin"]
    conn |> html_response(status) |> LazyHTML.from_fragment()
  end

  defp has_selector?(document, selector), do: LazyHTML.query(document, selector) |> Enum.any?()

  defp assert_password_form(document, token) do
    assert document
           |> LazyHTML.query("#setup-form input[type=hidden][name=token]")
           |> LazyHTML.attribute("value") == [token]

    for {id, name} <- [
          {"setup-password", "password"},
          {"setup-password-confirmation", "password_confirmation"}
        ] do
      selector =
        "#setup-form ##{id}[name=#{name}][type=password][required][autocomplete=new-password]"

      field = LazyHTML.query(document, selector)
      assert Enum.any?(field)
      assert LazyHTML.attribute(field, "value") in [[], [""]]
    end
  end

  defp assert_invalid_link(conn, token) do
    fields = if is_nil(token), do: %{}, else: %{"token" => token}
    assert_invalid_response(post(conn, ~p"/setup/preview", fields))
    credentials = Map.delete(params(token, valid_user_password()), "token")
    assert_invalid_response(post(conn, ~p"/setup", Map.merge(fields, credentials)))
  end

  defp assert_invalid_response(conn) do
    document = setup_document(conn, 400)

    assert document |> LazyHTML.query("#invalid-setup-link") |> LazyHTML.text() |> String.trim() ==
             "This setup link is invalid or expired. Ask your admin for a new one."

    refute has_selector?(document, "#setup-preview, #setup-form")
  end
end
