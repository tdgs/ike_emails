defmodule IkeEmails.Repo.Migrations.CreateMcp do
  use Ecto.Migration

  def change do
    # Each request verifies that an offline grant still has a live token family.
    create index(:attesto_refresh_tokens, [:subject, :expires_at])

    create table(:mcp_clients, primary_key: false) do
      add :id, :string, primary_key: true
      add :name, :string, null: false
      add :redirect_uris, {:array, :string}, null: false
      add :scopes, {:array, :string}, null: false
      timestamps(type: :utc_datetime)
    end

    create table(:mcp_connections, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :client_id, references(:mcp_clients, type: :string), null: false
      add :name, :string, null: false
      add :scopes, {:array, :string}, null: false
      add :expires_at, :utc_datetime, null: false
      add :last_used_at, :utc_datetime
      add :revoked_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create index(:mcp_connections, [:user_id])
    create index(:mcp_connections, [:client_id])

    alter table(:proposals) do
      add :connection_id, references(:mcp_connections, type: :uuid, on_delete: :nilify_all)
    end

    create index(:proposals, [:connection_id])

    create table(:mcp_drafts) do
      add :connection_id, references(:mcp_connections, type: :uuid, on_delete: :delete_all),
        null: false

      add :fields, :map, null: false
      add :filename, :string, null: false
      add :object_key, :string, null: false
      add :upload_until, :utc_datetime, null: false
      add :uploaded_at, :utc_datetime
      add :expires_at, :utc_datetime, null: false
      add :closed_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create index(:mcp_drafts, [:connection_id])
    create index(:mcp_drafts, [:expires_at])

    create table(:mcp_events) do
      add :connection_id, references(:mcp_connections, type: :uuid, on_delete: :delete_all),
        null: false

      add :operation, :string, null: false
      add :outcome, :string, null: false
      add :path, :string
      add :request_hash, :binary
      add :key_hash, :binary
      add :receipt, :map
      timestamps(type: :utc_datetime)
    end

    create unique_index(:mcp_events, [:connection_id, :key_hash])
  end
end
