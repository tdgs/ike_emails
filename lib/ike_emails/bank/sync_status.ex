defmodule IkeEmails.Bank.SyncStatus do
  @moduledoc "The active run and most recent result. Only counts, dates and fixed codes are stored."
  use Ecto.Schema
  import Ecto.Query
  alias IkeEmails.Repo

  @primary_key {:user_id, :id, autogenerate: false}
  schema "bank_sync_statuses" do
    field :run_id, Ecto.UUID
    field :started_at, :utc_datetime
    field :completed_at, :utc_datetime
    field :last_result, :map
  end

  def get(id), do: Repo.get(__MODULE__, id) || %__MODULE__{user_id: id}

  def begin_run(id) do
    status = %__MODULE__{user_id: id, run_id: Ecto.UUID.generate(), started_at: now()}

    Repo.insert!(status,
      conflict_target: :user_id,
      on_conflict: {:replace, [:run_id, :started_at]}
    )

    status.run_id
  end

  def finish(id, run, result) do
    Repo.update_all(from(s in __MODULE__, where: s.user_id == ^id and s.run_id == ^run),
      set: [run_id: nil, started_at: nil, completed_at: now(), last_result: result]
    )
  end

  defp now, do: DateTime.utc_now(:second)
end
