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
          {^resume, level} when is_binary(resume) -> level
          _ -> nil
        end

      {:authenticated,
       %{
         subject: subject(conn),
         auth_time: get_session(conn, :logged_in_at),
         choice: choice,
         requested: request.scope
       }}
    end
  end

  defp subject(conn), do: "user_" <> Integer.to_string(conn.assigns.current_scope.user.id)

  def narrow(_, %{choice: nil}, scopes, _), do: {:ok, scopes}

  def narrow(_, %{choice: choice}, scopes, _) do
    case Enum.find_index(OAuth.scopes(), &(&1 == choice)) do
      nil ->
        {:error, :invalid_scope}

      index ->
        selected = Enum.take(OAuth.scopes(), index + 1)

        if selected -- scopes == [],
          do: {:ok, selected ++ Enum.filter(scopes, &(&1 == "offline_access"))},
          else: {:error, :invalid_scope}
    end
  end

  def consent(conn, request, identity) do
    # Attesto binds the decision to the full request shown in the browser.
    # Only the matching signed session decision may narrow that request.
    case Interaction.consent_decision(conn, %{request | scope: identity.requested}, identity) do
      :allow when not is_nil(identity.choice) ->
        grant =
          OAuth.connect(conn.assigns.current_scope.user.id, request.client_id, request.scope)

        {:consented, %{identity | subject: "mcp_" <> grant.id}}

      nil ->
        with {:ok, id} <- Interaction.park(conn, request, subject: identity.subject) do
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
      levels = Enum.take_while(OAuth.levels(), fn {_, s} -> s in pending.request.scope end)

      conn
      # Keep the view token out of Referer without turning the form POST's Origin into null.
      |> put_resp_header("referrer-policy", "strict-origin")
      |> put_resp_header("cache-control", "no-store")
      |> render(:show,
        client: client,
        levels: levels,
        renewable: OAuth.renewable?(client, pending.request.scope),
        redirect_uri: pending.request.redirect_uri,
        form: Phoenix.Component.to_form(%{"view" => params["view"], "level" => "ledger:read"})
      )
    else
      _ -> invalid(conn)
    end
  end

  def create(conn, %{"decision" => decision, "view" => view} = params)
      when decision in ["allow", "deny"] do
    user = conn.assigns.current_scope.user
    level = params["level"]

    with {:ok, pending} <- Interaction.pending(conn, view, subject: subject(conn)),
         true <-
           decision == "deny" or (level in OAuth.scopes() and level in pending.request.scope),
         :ok <-
           if(decision == "allow" and level == "ledger:write",
             do: Accounts.check_password(user, params["password"]),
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
      |> put_session(:oauth_decision, {pending.resume_id, level})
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
