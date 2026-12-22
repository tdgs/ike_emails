defmodule IkeEmailsWeb.AdminController do
  use IkeEmailsWeb, :controller

  alias IkeEmails.Accounts
  alias IkeEmailsWeb.UserAuth
  import Phoenix.Component, only: [to_form: 1, to_form: 2]

  def new(conn, params), do: render_admin(conn, to_form(%{}, as: :user), page(params))

  defp render_admin(conn, form, page) do
    scope = conn.assigns.current_scope

    with {:ok, directory} <- Accounts.paginate_users(scope, page),
         {:ok, invitations} <- Accounts.list_pending_invitations(scope) do
      render(conn, :new,
        form: form,
        directory: directory,
        invitations: invitations,
        role_form: to_form(%{})
      )
    else
      {:error, :forbidden} -> UserAuth.deny_admin(conn)
    end
  end

  def create(conn, _) do
    email =
      case conn.body_params do
        %{"user" => %{"email" => email}} -> email
        _ -> nil
      end

    case Accounts.invite_user(conn.assigns.current_scope, email) do
      {:ok, invitation} ->
        link = IkeEmailsWeb.Endpoint.url() <> ~p"/setup" <> "#" <> invitation.token
        render(conn, :created, email: invitation.email, link: link)

      {:error, :forbidden} ->
        UserAuth.deny_admin(conn)

      {:error, changeset} ->
        conn |> put_status(422) |> render_admin(to_form(changeset, as: :user), 1)
    end
  end

  def set_admin(conn, _) do
    with id when is_integer(id) <- positive_integer(conn.path_params["id"]),
         decision when decision in ["grant", "revoke"] <- conn.body_params["decision"] do
      enabled? = decision == "grant"
      path = ~p"/admin?page=#{page(conn.body_params)}"

      case Accounts.set_user_admin(conn.assigns.current_scope, id, enabled?) do
        {:ok, user} ->
          action = if enabled?, do: "granted to", else: "revoked for"
          conn |> put_flash(:info, "Admin access #{action} #{user.email}.") |> redirect(to: path)

        {:error, :forbidden} ->
          UserAuth.deny_admin(conn)

        {:error, reason} ->
          message =
            case reason do
              :self -> "You cannot change your own admin access."
              :not_found -> "User not found."
              _ -> "Could not update admin access."
            end

          conn |> put_flash(:error, message) |> redirect(to: path)
      end
    else
      _ -> conn |> put_status(400) |> text("Invalid admin role request.")
    end
  end

  defp page(params), do: positive_integer(params["page"]) || 1

  defp positive_integer(<<first, _::binary>> = value)
       when first in ?0..?9 and byte_size(value) <= 19 do
    case Integer.parse(value) do
      {number, ""} when number in 1..9_223_372_036_854_775_807 -> number
      _ -> nil
    end
  end

  defp positive_integer(_), do: nil
end
