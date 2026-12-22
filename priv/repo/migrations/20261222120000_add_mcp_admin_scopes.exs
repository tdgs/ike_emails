defmodule IkeEmails.Repo.Migrations.AddMcpAdminScopes do
  use Ecto.Migration

  # Clients that registered for every scope now discover the admin ones too, and
  # would be refused when they ask for them. Existing connections do not change.
  def up do
    execute """
    UPDATE mcp_clients
    SET scopes = scopes || ARRAY['admin:read','admin:invite']::varchar[]
    WHERE scopes @> ARRAY['ledger:read','ledger:prepare','ledger:write']::varchar[]
    """
  end

  def down do
    execute "UPDATE mcp_clients SET scopes = array_remove(array_remove(scopes, 'admin:read'), 'admin:invite')"
  end
end
