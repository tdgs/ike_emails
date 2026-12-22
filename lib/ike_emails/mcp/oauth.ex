defmodule IkeEmails.MCP.OAuth do
  @moduledoc "Public native and hosted clients. Each authorization has a distinct, revocable token subject."
  import Ecto.Query
  alias IkeEmails.{Repo, MCP}
  alias IkeEmails.Accounts.Scope
  alias IkeEmails.MCP.{Client, Connection}
  alias IkeEmailsWeb.ConsentController

  @access_ttl 900
  @grant_ttl 90 * 86400
  @claude_callback "https://claude.ai/api/mcp/auth_callback"

  @ledger ~w(ledger:read ledger:prepare ledger:write)
  @admin ~w(admin:read admin:invite)

  def scopes, do: @ledger ++ @admin

  def levels,
    do: [
      {"Read only", "ledger:read"},
      {"Prepare for review", "ledger:prepare"},
      {"Direct editing", "ledger:write"}
    ]

  def admin_levels,
    do: [{"View users and invites", "admin:read"}, {"Invite users", "admin:invite"}]

  # Shown in Settings, for example "Read only · Invite users"
  def level(scopes) do
    [levels(), admin_levels()]
    |> Enum.map(fn ladder ->
      Enum.find_value(Enum.reverse(ladder), fn {title, s} -> if s in scopes, do: title end)
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  @doc "Every scope a tool of this level needs. Each connection has ledger:read."
  def required("admin:" <> _ = scope), do: ["ledger:read" | up_to(@admin, scope)]
  def required(scope), do: up_to(@ledger, scope)

  @doc "The scopes of the choices on the consent page, or nil when one was not offered."
  def select(level, admin) do
    ledger = up_to(@ledger, level)
    extra = up_to(@admin, admin)
    if ledger != [] and (extra != [] or admin in [nil, ""]), do: ledger ++ extra
  end

  @doc "Leaves out the admin scopes unless the user is an admin now."
  def available(scopes, scope), do: if(Scope.admin?(scope), do: scopes, else: scopes -- @admin)

  def password_required?(scopes), do: Enum.any?(~w(ledger:write admin:invite), &(&1 in scopes))

  defp up_to(ladder, scope) do
    case Enum.find_index(ladder, &(&1 == scope)) do
      nil -> []
      index -> Enum.take(ladder, index + 1)
    end
  end

  def options do
    [
      issuer: MCP.origin(),
      audience: MCP.origin() <> "/mcp",
      repo: Repo,
      trusted_proxies: ["172.16.0.0/12"],
      keystore: Attesto.Keystore.Static,
      principal_kinds: [
        Attesto.PrincipalKind.new("connection", "mcp_",
          required_claims: [{"client_id", :non_empty_string}]
        )
      ],
      scopes_supported: scopes() ++ ["offline_access"],
      resource_indicators: [allowed_resources: [MCP.origin() <> "/mcp"]],
      grant_types_supported: ~w(authorization_code refresh_token),
      token_endpoint_auth_methods_supported: ["none"],
      require_pkce: true,
      registration_enabled: true,
      registration_default_application_type: "native",
      registration_default_scope: :scopes_supported,
      native_apps: [loopback_include_localhost: true],
      register_client: &__MODULE__.register/1,
      load_client: &__MODULE__.client/1,
      client_id: &__MODULE__.id/1,
      client_redirect_uris: &__MODULE__.redirects/1,
      verify_client_secret: &__MODULE__.no_secret/2,
      client_public?: &__MODULE__.public?/1,
      client_native?: &__MODULE__.native?/1,
      authorize_scope: &__MODULE__.authorize/2,
      authorize_subject_scope: &ConsentController.narrow/4,
      authenticate_resource_owner: &ConsentController.authenticate/3,
      consent: &ConsentController.consent/3,
      interaction_browser_binding: &AttestoPhoenix.Interaction.BrowserBinding.binding/1,
      load_principal: &__MODULE__.load/1,
      build_principal: &__MODULE__.principal/3,
      build_refresh_principal: &__MODULE__.refresh/2,
      issue_refresh_token?: &__MODULE__.renewable?/2,
      access_token_ttl: @access_ttl,
      refresh_token_ttl: 30 * 86400,
      refresh_token_max_lifetime: @grant_ttl,
      refresh_token_rotation_grace_seconds: 0,
      code_store: AttestoPhoenix.Store.EctoCodeStore,
      refresh_store: AttestoPhoenix.Store.EctoRefreshStore,
      replay_check: &AttestoPhoenix.Store.EctoReplayCheck.check_and_record/2,
      nonce_store: AttestoPhoenix.Store.EctoNonceStore,
      sweep_interval_ms: 60_000
    ]
  end

  def register(
        %{"token_endpoint_auth_method" => "none", "client_id" => id, "redirect_uris" => uris} =
          meta
      ) do
    client = %Client{id: id, redirect_uris: uris}
    hosted = claude_hosted?(client)
    grants = Map.get(meta, "grant_types", ["authorization_code"])
    name = meta["client_name"] || if(hosted, do: "Claude (hosted)", else: "Local assistant")

    if is_binary(name) and byte_size(name) in 1..120 and
         (hosted or (length(uris) in 1..4 and Enum.all?(uris, &loopback?/1))) and
         grants -- ~w(authorization_code refresh_token) == [] do
      scopes = String.split(meta["scope"] || Enum.join(scopes() ++ ["offline_access"], " "))

      Repo.insert(%{
        client
        | name: name,
          scopes: scopes,
          refresh_requested: "refresh_token" in grants
      })
    else
      {:error, :invalid_client_metadata}
    end
  end

  def register(_), do: {:error, :invalid_client_metadata}

  defp loopback?(uri) do
    case URI.new(uri) do
      {:ok,
       %URI{
         scheme: "http",
         host: host,
         port: port,
         userinfo: nil,
         fragment: nil,
         query: nil,
         path: "/callback"
       }} ->
        host in ["localhost", "127.0.0.1", "::1"] and port in 1..65535

      _ ->
        false
    end
  end

  def id(client), do: client.id
  def redirects(client), do: client.redirect_uris
  def public?(_), do: true
  def claude_hosted?(%Client{redirect_uris: uris}), do: uris == [@claude_callback]
  def native?(%Client{} = client), do: not claude_hosted?(client)
  def no_secret(_, _), do: false

  def client(id) do
    case Repo.get(Client, id) do
      nil -> {:error, :not_found}
      c -> {:ok, c}
    end
  end

  def authorize(client, requested) when is_list(requested) do
    selected = if requested == [], do: ["ledger:read"], else: requested
    normalized = normalize_scopes(selected)

    if selected == Enum.uniq(selected) and normalized -- requestable(client.scopes) == [] and
         selected -- (scopes() ++ ["offline_access"]) == [] and
         cumulative_scopes?(normalized),
       do: {:ok, normalized},
       else: {:error, :invalid_scope}
  end

  def authorize(_, _), do: {:error, :invalid_scope}

  # Clients that registered for the whole ledger before the admin scopes existed
  # now discover them too. The user still has to be an admin and choose them.
  defp requestable(registered),
    do: if(@ledger -- registered == [], do: registered ++ @admin, else: registered)

  defp normalize_scopes(selected) do
    Enum.filter(scopes() ++ ["offline_access"], &(&1 in selected))
  end

  defp cumulative_scopes?(selected) do
    "ledger:read" in selected and
      Enum.all?([@ledger, @admin], fn ladder ->
        List.starts_with?(ladder, Enum.filter(ladder, &(&1 in selected)))
      end)
  end

  # MCP clients can request refresh at registration without adding an OAuth scope.
  def renewable?(%{refresh_requested: requested}, scopes),
    do: requested or "offline_access" in scopes

  def connect(user_id, client_id, scopes) do
    {:ok, client} = client(client_id)

    lifetime = if renewable?(client, scopes), do: @grant_ttl, else: @access_ttl

    Repo.insert!(%Connection{
      user_id: user_id,
      client_id: client_id,
      name: client.name,
      scopes: scopes,
      refresh_requested: client.refresh_requested,
      expires_at: DateTime.add(MCP.now(), lifetime)
    })
  end

  def active(id),
    do:
      from(c in Connection,
        where: c.id == ^id and is_nil(c.revoked_at) and c.expires_at > ^MCP.now()
      )

  def load("mcp_" <> id) do
    with {:ok, id} <- Ecto.UUID.cast(id), %Connection{} = c <- Repo.one(active(id)) do
      {:ok,
       %{
         id: c.id,
         user_id: c.user_id,
         client_id: c.client_id,
         scopes: c.scopes,
         renewable: renewable?(c, c.scopes)
       }}
    else
      _ -> {:error, :not_found}
    end
  end

  def load(_), do: {:error, :not_found}

  def principal(client, sub, scopes) do
    with {:ok, p} <- load(sub), true <- p.client_id == client.id and scopes -- p.scopes == [] do
      %{kind: "connection", sub: sub, scopes: scopes, claims: %{"client_id" => client.id}}
    else
      _ -> {:error, :access_denied}
    end
  end

  def refresh(client, ctx) do
    case principal(client, ctx.subject, ctx.scope) do
      {:error, _} -> {:error, :invalid_grant}
      p -> p
    end
  end

  def verify(p, %{"client_id" => client, "sub" => subject}, _) when p.client_id == client do
    # Each consent creates a new subject. Attesto deletes the refresh rows
    # for that subject when its family is revoked or replayed.
    if not p.renewable or refresh_active?(subject), do: {:ok, p}, else: {:error, :revoked}
  end

  def verify(_, _, _), do: {:error, :invalid}

  def upload_allowed?(%Connection{} = c) do
    "ledger:prepare" in c.scopes and
      (not renewable?(c, c.scopes) or refresh_active?("mcp_" <> c.id))
  end

  defp refresh_active?(subject) do
    Repo.exists?(
      from r in AttestoPhoenix.Schema.RefreshToken,
        where: r.subject == ^subject and not r.family_revoked and r.expires_at > ^MCP.now()
    )
  end
end
