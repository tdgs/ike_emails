defmodule IkeEmails.Repo.Migrations.CreateUserInvitations do
  use Ecto.Migration

  def change do
    create table(:user_invitations) do
      add :email, :string, null: false
      add :token_hash, :binary, null: false
      add :expires_at, :utc_datetime, null: false
    end

    create unique_index(:user_invitations, [:email])
    create unique_index(:user_invitations, [:token_hash])
  end
end
