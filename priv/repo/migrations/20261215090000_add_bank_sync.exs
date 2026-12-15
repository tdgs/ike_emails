defmodule IkeEmails.Repo.Migrations.AddBankSync do
  use Ecto.Migration

  def change do
    alter table(:user_settings) do
      add :bank_credentials_sealed, :text
      add :bank_credentials_salt, :string
    end

    create table(:bank_sync_statuses, primary_key: false) do
      add :user_id, references(:users, on_delete: :delete_all), primary_key: true
      add :run_id, :uuid
      add :started_at, :utc_datetime
      add :completed_at, :utc_datetime
      add :last_result, :map
    end
  end
end
