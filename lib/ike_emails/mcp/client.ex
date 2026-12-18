defmodule IkeEmails.MCP.Client do
  use Ecto.Schema
  @primary_key {:id, :string, autogenerate: false}
  schema "mcp_clients" do
    field :name, :string
    field :redirect_uris, {:array, :string}
    field :scopes, {:array, :string}
    field :refresh_requested, :boolean, default: false
    timestamps(type: :utc_datetime)
  end
end
