defmodule IkeEmails.Bank.SyncRunner do
  @moduledoc """
  A temporary coordinator per user. Only the id goes to the supervisor.
  Authorize once, then supervise a linked task independently of the LiveView.
  """
  use GenServer, restart: :temporary

  require Logger

  alias IkeEmails.Accounts
  alias IkeEmails.Accounts.Scope
  alias IkeEmails.Bank.{Access, Import, SyncStatus}
  alias IkeEmails.Chrome.Secret
  alias IkeEmails.Settings

  def subscribe(scope),
    do: Phoenix.PubSub.subscribe(IkeEmails.PubSub, Access.topic(Scope.user_id(scope)))

  def status(scope) do
    id = Scope.user_id(scope)
    status = SyncStatus.get(id)

    # Reconcile a stale marker after a restart on the first read. A concurrent
    # completion or a new run wins by the run_id condition on finish.
    if status.run_id && !GenServer.whereis(Access.name(id)) do
      SyncStatus.finish(id, status.run_id, interrupted())
      SyncStatus.get(id)
    else
      status
    end
  end

  def start(%Scope{} = scope, password) when is_binary(password) do
    id = Scope.user_id(scope)

    case DynamicSupervisor.start_child(IkeEmails.Bank.Supervisor, {__MODULE__, id}) do
      {:ok, pid} -> GenServer.call(pid, {:start, Secret.new(password)}, :infinity)
      {:error, {:already_started, _}} -> {:error, :already_running}
      {:error, _} -> {:error, :unavailable}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def start_link(id), do: GenServer.start_link(__MODULE__, id, name: Access.name(id))

  @impl true
  def init(id) do
    Process.flag(:sensitive, true)
    Process.flag(:trap_exit, true)
    {:ok, id, 10_000}
  end

  @impl true
  def handle_call({:start, password}, _from, id) when is_integer(id) do
    scope = id |> Accounts.get_user!() |> Scope.for_user()

    case Settings.unseal_bank_credentials(scope, Secret.reveal(password)) do
      {:ok, credentials} ->
        run = SyncStatus.begin_run(id)
        Access.notify(id, :started)

        task =
          Task.Supervisor.async(IkeEmails.TaskSupervisor, fn ->
            Process.flag(:sensitive, true)

            try do
              Import.run(scope, credentials)
            catch
              kind, error ->
                # Not the message or the stacktrace, which can hold what the bank sent
                name = if is_exception(error), do: inspect(error.__struct__)
                Logger.error("Bank sync crashed: #{kind} #{name}")
                interrupted()
            end
          end)

        {:reply, :ok, %{id: id, run: run, ref: task.ref}}

      {:error, reason} ->
        {:stop, :normal, {:error, reason}, id}
    end
  end

  @impl true
  def handle_info(:timeout, id), do: {:stop, :normal, id}
  def handle_info({ref, result}, %{ref: ref} = state), do: finish(state, result)

  def handle_info({:DOWN, ref, :process, _, _}, %{ref: ref} = state),
    do: finish(state, interrupted())

  def handle_info({:EXIT, _, _}, state), do: {:noreply, state}

  defp finish(%{id: id, run: run} = state, result) do
    SyncStatus.finish(id, run, result)
    Registry.unregister(IkeEmails.Bank.Registry, id)
    Access.notify(id, :finished)
    {:stop, :normal, state}
  end

  defp interrupted, do: %{"outcome" => "interrupted", "error" => "interrupted"}

  @impl true
  def format_status(status), do: Map.replace(status, :message, :redacted)
end
