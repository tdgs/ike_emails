defmodule IkeEmails.MCP.Draft do
  use Ecto.Schema

  schema "mcp_drafts" do
    belongs_to :connection, IkeEmails.MCP.Connection, type: :binary_id
    field :fields, :map
    field :filename, :string
    field :object_key, :string
    field :upload_until, :utc_datetime
    field :uploaded_at, :utc_datetime
    field :expires_at, :utc_datetime
    field :closed_at, :utc_datetime
    timestamps(type: :utc_datetime)
  end
end
