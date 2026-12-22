defmodule IkeEmails.MCP.Invitations do
  @moduledoc """
  Setup links for new users. The token is derived from the connection and the
  idempotency key, so a retry returns the same link and the receipt holds no secret.
  """
  alias IkeEmails.{Accounts, MCP}
  alias IkeEmailsWeb.Endpoint

  def create(scope, c, key, email) do
    with {:ok, invitation} <- Accounts.invite_user(scope, email, token(c, key)) do
      {:ok, %{"expires_at" => DateTime.to_iso8601(invitation.expires_at)}, "/admin"}
    end
  end

  # An accepted, expired or replaced invitation has no link to return.
  def ticket(c, key, receipt) do
    token = token(c, key)

    with {:ok, email} <- Accounts.invitation_email(token) do
      {:ok,
       Map.merge(receipt, %{"email" => email, "setup_url" => MCP.origin() <> "/setup#" <> token})}
    end
  end

  # 32 bytes, as the random tokens of the Admin page
  defp token(c, key) do
    secret =
      Plug.Crypto.KeyGenerator.generate(Endpoint.config(:secret_key_base), "mcp invitation")

    :crypto.mac(:hmac, :sha256, secret, c.id <> key) |> Base.url_encode64(padding: false)
  end
end
