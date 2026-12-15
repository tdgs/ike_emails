defmodule IkeEmails.MCP.Maintenance do
  @moduledoc "Per-minute limits on the single application node and expired upload cleanup."
  use GenServer
  import Ecto.Query
  alias IkeEmails.{Repo, MCP}

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  def allow?(key, max), do: :ets.update_counter(__MODULE__, key, {2, 1}, {key, 0}) <= max
  @impl true
  def init(_) do
    :ets.new(__MODULE__, [:named_table, :public, :set, write_concurrency: true])
    :timer.send_interval(60_000, :reset)
    :timer.send_interval(600_000, :clean)
    {:ok, nil}
  end

  @impl true
  def handle_info(:reset, state) do
    :ets.delete_all_objects(__MODULE__)
    {:noreply, state}
  end

  def handle_info(:clean, state) do
    Task.Supervisor.start_child(IkeEmails.TaskSupervisor, fn ->
      cutoff = DateTime.add(MCP.now(), -1, :day)

      Repo.delete_all(
        from c in MCP.Client,
          as: :client,
          where:
            c.inserted_at < ^cutoff and
              not exists(from g in MCP.Connection, where: g.client_id == parent_as(:client).id)
      )

      MCP.Drafts.clean()
    end)

    {:noreply, state}
  end
end
