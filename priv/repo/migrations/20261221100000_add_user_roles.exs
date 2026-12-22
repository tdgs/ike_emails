defmodule IkeEmails.Repo.Migrations.AddUserRoles do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :roles, {:array, :string}, null: false, default: ["user"]
    end

    create constraint(:users, :users_roles_check,
             check: "roles IN (ARRAY['user']::varchar[], ARRAY['user','admin']::varchar[])"
           )
  end
end
