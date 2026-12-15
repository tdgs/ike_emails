defmodule IkeEmails.MCP.Event do
  use Ecto.Schema

  schema "mcp_events" do
    belongs_to :connection, IkeEmails.MCP.Connection, type: :binary_id
    field :operation, :string
    field :outcome, :string
    field :path, :string
    field :request_hash, :binary
    field :key_hash, :binary
    field :receipt, :map
    timestamps(type: :utc_datetime)
  end
end
