defmodule IkeEmails.Repo.Migrations.AddMcpRefreshRequested do
  use Ecto.Migration

  def change do
    alter table(:mcp_clients) do
      add :refresh_requested, :boolean, null: false, default: false
    end

    alter table(:mcp_connections) do
      add :refresh_requested, :boolean, null: false, default: false
    end
  end
end
