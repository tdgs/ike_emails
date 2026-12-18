defmodule IkeEmails.MCP.Connection do
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "mcp_connections" do
    belongs_to :user, IkeEmails.Accounts.User
    belongs_to :client, IkeEmails.MCP.Client, type: :string
    field :name, :string
    field :scopes, {:array, :string}
    field :refresh_requested, :boolean, default: false
    field :expires_at, :utc_datetime
    field :refresh_active, :boolean, virtual: true
    field :last_used_at, :utc_datetime
    field :revoked_at, :utc_datetime
    timestamps(type: :utc_datetime)
  end
end
