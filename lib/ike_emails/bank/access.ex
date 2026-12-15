defmodule IkeEmails.Bank.Access do
  @moduledoc """
  A sync and a credential change are mutually exclusive on our single server.
  The sync worker owns the same registry key for its lifetime.
  """
  alias IkeEmails.Accounts.Scope

  def name(id), do: {:via, Registry, {IkeEmails.Bank.Registry, id}}
  def topic(id), do: "bank:#{id}"

  def notify(id, event), do: Phoenix.PubSub.broadcast(IkeEmails.PubSub, topic(id), {:bank, event})

  def change(scope, fun) do
    id = Scope.user_id(scope)

    case Registry.register(IkeEmails.Bank.Registry, id, :editing) do
      {:ok, _} ->
        result =
          try do
            fun.()
          after
            Registry.unregister(IkeEmails.Bank.Registry, id)
          end

        if result == :ok, do: notify(id, :configured)
        result

      {:error, _} ->
        {:error, :already_running}
    end
  end
end
