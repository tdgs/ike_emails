defmodule IkeEmailsWeb.SetupController do
  use IkeEmailsWeb, :controller

  alias IkeEmails.Accounts
  import Phoenix.Component, only: [to_form: 1, to_form: 2]

  plug :require_signed_out

  defp require_signed_out(conn, _) do
    if conn.assigns.current_scope do
      conn |> render(:new, form: nil) |> halt()
    else
      conn
    end
  end

  def new(conn, _), do: render(conn, :new, form: to_form(%{}))
  def preview(conn, _), do: show_form(conn, conn.body_params["token"], [])

  def create(conn, _) do
    token = conn.body_params["token"]

    case conn.body_params do
      %{"password" => password, "password_confirmation" => password} when is_binary(password) ->
        case Accounts.accept_invitation(token, password) do
          {:ok, _user} ->
            conn
            |> put_flash(:info, "Account created. Log in with your new password.")
            |> redirect(to: ~p"/login")

          {:error, :invalid_invitation} ->
            invalid(conn)

          {:error, changeset} ->
            show_form(conn, token, changeset.errors)
        end

      _ ->
        show_form(conn, token, password_confirmation: {"Enter the same password twice.", []})
    end
  end

  defp show_form(conn, token, errors) do
    case Accounts.invitation_email(token) do
      {:ok, email} ->
        form =
          to_form(%{"token" => token, "password" => "", "password_confirmation" => ""},
            errors: errors
          )

        conn
        |> put_status(if(errors == [], do: 200, else: 422))
        |> render(:edit, email: email, form: form)

      {:error, :invalid_invitation} ->
        invalid(conn)
    end
  end

  defp invalid(conn), do: conn |> put_status(400) |> render(:invalid)
end
