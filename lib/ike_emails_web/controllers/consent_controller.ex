defmodule IkeEmailsWeb.ConsentController do
  use IkeEmailsWeb, :controller
  alias AttestoPhoenix.Interaction
  alias IkeEmails.{Accounts, MCP.OAuth}

  def authenticate(conn, request, opts) do
    if opts.force_reauth do
      {:error, :login_required}
    else
      resume = conn.query_params["resume"]

      choice =
        case get_session(conn, :oauth_decision) do
          {^resume, selected} when is_binary(resume) and is_list(selected) -> selected
          _ -> nil
        end

      {:authenticated,
       %{
         subject: subject(conn),
         auth_time: get_session(conn, :logged_in_at),
         choice: choice,
         requested: OAuth.available(request.scope, conn.assigns.current_scope)
       }}
    end
  end

  defp subject(conn), do: "user_" <> Integer.to_string(conn.assigns.current_scope.user.id)

  def narrow(_, %{choice: nil, requested: requested}, _, _), do: {:ok, requested}

  def narrow(_, %{choice: choice, requested: requested}, _, _) do
    if choice -- requested == [],
      do: {:ok, choice ++ Enum.filter(requested, &(&1 == "offline_access"))},
      else: {:error, :invalid_scope}
  end

  def consent(conn, request, identity) do
    # Attesto binds the decision to the full request shown in the browser.
    # Only the matching signed session decision may narrow that request.
    # Both reading and parking use it, or approving again would never match.
    shown = %{request | scope: identity.requested}

    case Interaction.consent_decision(conn, shown, identity) do
      :allow when not is_nil(identity.choice) ->
        grant =
          OAuth.connect(conn.assigns.current_scope.user.id, request.client_id, request.scope)

        {:consented, %{identity | subject: "mcp_" <> grant.id}}

      nil ->
        with {:ok, id} <- Interaction.park(conn, shown, subject: identity.subject) do
          view = Interaction.view_token(conn, id)
          {:halt, redirect(conn, to: ~p"/oauth/consent?view=#{view}")}
        else
          _ -> {:error, :temporarily_unavailable}
        end

      _ ->
        {:denied, :user_denied}
    end
  end

  def show(conn, params) do
    with {:ok, pending} <- Interaction.pending(conn, params["view"], subject: subject(conn)),
         {:ok, client} <- OAuth.client(pending.client_id) do
      scopes = OAuth.available(pending.request.scope, conn.assigns.current_scope)

      conn
      # Keep the view token out of Referer without turning the form POST's Origin into null.
      |> put_resp_header("referrer-policy", "strict-origin")
      |> put_resp_header("cache-control", "no-store")
      |> render(:show,
        client: client,
        levels: Enum.take_while(OAuth.levels(), fn {_, s} -> s in scopes end),
        admin_levels: Enum.take_while(OAuth.admin_levels(), fn {_, s} -> s in scopes end),
        renewable: OAuth.renewable?(client, pending.request.scope),
        redirect_uri: pending.request.redirect_uri,
        form:
          Phoenix.Component.to_form(%{
            "view" => params["view"],
            "level" => "ledger:read",
            "admin" => ""
          })
      )
    else
      _ -> invalid(conn)
    end
  end

  def create(conn, %{"decision" => decision, "view" => view} = params)
      when decision in ["allow", "deny"] do
    scope = conn.assigns.current_scope
    selected = if decision == "allow", do: OAuth.select(params["level"], params["admin"])

    with {:ok, pending} <- Interaction.pending(conn, view, subject: subject(conn)),
         true <-
           decision == "deny" or
             (is_list(selected) and
                selected -- OAuth.available(pending.request.scope, scope) == []),
         :ok <-
           if(decision == "allow" and OAuth.password_required?(selected),
             do: Accounts.check_password(scope.user, params["password"]),
             else: :ok
           ),
         :ok <-
           Interaction.decide(
             conn,
             pending.resume_id,
             if(decision == "allow", do: :allow, else: :deny),
             subject(conn)
           ) do
      conn
      |> put_session(:oauth_decision, {pending.resume_id, selected})
      |> redirect(to: ~p"/oauth/authorize?resume=#{pending.resume_id}")
    else
      {:error, reason} when reason in [:invalid_password, :locked] ->
        conn
        |> put_flash(:error, "Password verification failed.")
        |> redirect(to: ~p"/oauth/consent?view=#{view}")

      _ ->
        invalid(conn)
    end
  end

  def create(conn, _), do: invalid(conn)

  defp invalid(conn) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_status(:bad_request)
    |> text("Invalid or expired consent request. Restart the connection from your MCP client.")
  end
end
