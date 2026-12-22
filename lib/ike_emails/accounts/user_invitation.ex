defmodule IkeEmails.Accounts.UserInvitation do
  use Ecto.Schema

  schema "user_invitations" do
    field :email, :string
    field :token_hash, :binary, redact: true
    field :expires_at, :utc_datetime
  end
end
