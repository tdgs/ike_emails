defmodule IkeEmails.Banking do
  @moduledoc """
  The bank transactions pushed by the bank crawler.
  """

  import Ecto.Query, warn: false

  alias IkeEmails.Accounts.Scope
  alias IkeEmails.Banking.{Transaction, TransactionFilter}
  alias IkeEmails.Money
  alias IkeEmails.MonthClose.Proposal
  alias IkeEmails.Repo

  # The bank books a transfer and its fee under one transaction id, so a
  # transaction is told apart by its amount and description as well. Two users
  # can have the same bank line.
  @key [:user_id, :transaction_id, :amount, :description]

  @doc """
  Returns all the transactions of the user, newest first.
  """
  def list_transactions(%Scope{} = scope) do
    Repo.all(
      from t in Transaction,
        where: t.user_id == ^Scope.user_id(scope),
        order_by: [desc: t.date, desc: t.id]
    )
  end

  @page_size 50

  @doc "One page of bank history and totals across all matching pages, in cents."
  def paginate_transactions(%Scope{} = scope, %TransactionFilter{} = filters) do
    totals = transaction_totals(scope, filters)
    pages = max(1, ceil(totals.count / @page_size))
    page = filters.page |> max(1) |> min(pages)

    transactions =
      scope
      |> export_transactions(filters)
      |> limit(@page_size)
      |> offset(^((page - 1) * @page_size))
      |> preload(:invoices)
      |> Repo.all()

    %{transactions: transactions, totals: totals, page: page, pages: pages}
  end

  def transaction_totals(%Scope{} = scope, %TransactionFilter{} = filters) do
    {count, credits, debits} =
      scope
      |> filtered_transactions(filters)
      |> select(
        [t],
        {count(t.id), filter(sum(t.amount), t.amount > 0), filter(sum(t.amount), t.amount < 0)}
      )
      |> Repo.one!()

    incoming = if credits, do: Money.cents_from_decimal(credits), else: 0
    outgoing = if debits, do: abs(Money.cents_from_decimal(debits)), else: 0
    %{count: count, incoming: incoming, outgoing: outgoing, net: incoming - outgoing}
  end

  @doc "The ordered, unpaginated query for streaming a user's bank history."
  def export_transactions(%Scope{} = scope, %TransactionFilter{} = filters) do
    order =
      case filters.sort do
        "newest" -> [desc: :date, desc: :id]
        "oldest" -> [asc: :date, asc: :id]
        "highest" -> [desc: :amount, desc: :id]
        "lowest" -> [asc: :amount, asc: :id]
      end

    scope |> filtered_transactions(filters) |> order_by(^order)
  end

  defp filtered_transactions(scope, filters) do
    query = from t in Transaction, as: :transaction, where: t.user_id == ^Scope.user_id(scope)
    query = if filters.from, do: where(query, [t], t.date >= ^filters.from), else: query
    query = if filters.to, do: where(query, [t], t.date <= ^filters.to), else: query

    query =
      if filters.min,
        do: where(query, [t], fragment("abs(?)", t.amount) >= ^filters.min),
        else: query

    query =
      if filters.max,
        do: where(query, [t], fragment("abs(?)", t.amount) <= ^filters.max),
        else: query

    query =
      case filters.direction do
        "in" -> where(query, [t], t.amount > 0)
        "out" -> where(query, [t], t.amount < 0)
        "all" -> query
      end

    query |> search_transactions(filters.search) |> filter_status(filters.status)
  end

  defp search_transactions(query, ""), do: query

  defp search_transactions(query, search) do
    # PostgreSQL's C locale folds only ASCII. Normalize Greek capitals and final
    # sigma explicitly, and use strpos so % and _ in bank references stay literal.
    term = search |> String.downcase() |> String.replace("ς", "σ")

    predicate =
      Enum.reduce(
        [:description, :transaction_id, :sender_details, :additional_information],
        false,
        fn field, acc ->
          dynamic(
            [t],
            ^acc or
              fragment(
                "strpos(translate(lower(?), 'ΑΒΓΔΕΖΗΘΙΚΛΜΝΞΟΠΡΣΤΥΦΧΨΩΆΈΉΊΌΎΏΪΫς', 'αβγδεζηθικλμνξοπρστυφχψωάέήίόύώϊϋσ'), ?) > 0",
                field(t, ^field),
                ^term
              )
          )
        end
      )

    where(query, ^predicate)
  end

  defp filter_status(query, "all"), do: query

  defp filter_status(query, status) do
    # Mirror status/1 without multiplying amounts for payments with several invoices.
    linked =
      from l in "invoice_transactions",
        where: l.transaction_id == parent_as(:transaction).id,
        select: 1

    case status do
      "invoiced" -> where(query, [t], exists(linked))
      "exempt" -> where(query, [t], not exists(linked) and t.no_invoice)
      "missing" -> where(query, [t], not exists(linked) and not t.no_invoice and t.amount < 0)
      "income" -> where(query, [t], not exists(linked) and not t.no_invoice and t.amount >= 0)
    end
  end

  @doc """
  Gets a transaction of the user with its invoices. Raises when there is none,
  which is also the case for the transaction of another user.
  """
  def get_transaction!(%Scope{} = scope, id) do
    Transaction
    |> Repo.get_by!(id: id, user_id: Scope.user_id(scope))
    |> Repo.preload(:invoices)
  end

  @doc """
  The transactions of the user booked in a month, oldest first, with their invoices
  and what the month-close agent proposes for them.
  """
  def list_transactions_for_month(%Scope{} = scope, year, month) do
    first = Date.new!(year, month, 1)
    last = Date.end_of_month(first)

    Repo.all(
      from t in Transaction,
        where: t.user_id == ^Scope.user_id(scope),
        where: t.date >= ^first and t.date <= ^last,
        order_by: [asc: t.date, asc: t.transaction_id, asc: t.id],
        preload: [:invoices, proposal: [:invoice, :connection]]
    )
  end

  @doc """
  The first days of the months that have transactions of the user, latest first.
  """
  def months_with_transactions(%Scope{} = scope) do
    Repo.all(
      from t in Transaction,
        where: t.user_id == ^Scope.user_id(scope),
        distinct: true,
        select: fragment("date_trunc('month', ?)::date", t.date),
        order_by: [desc: fragment("date_trunc('month', ?)::date", t.date)]
    )
  end

  @doc """
  Where a transaction stands in the reconciliation, from its loaded invoices:

    * `:invoiced` - it has at least one invoice
    * `:exempt` - it was marked as needing no invoice
    * `:missing` - money out, without either
    * `:income` - money in, without either
  """
  def status(%Transaction{invoices: %Ecto.Association.NotLoaded{}}) do
    raise ArgumentError, "the invoices of the transaction must be preloaded"
  end

  def status(%Transaction{invoices: [_ | _]}), do: :invoiced
  def status(%Transaction{no_invoice: true}), do: :exempt

  def status(%Transaction{amount: amount}) do
    if Decimal.negative?(amount), do: :missing, else: :income
  end

  @doc """
  Counts the transactions per status, the total of the missing ones in cents, and
  `paid_reconciled`: the payments (money out) that are invoiced or exempt. Money in can
  be invoiced or exempt too, so the payments that are done are not those two counts.
  """
  def month_summary(transactions) do
    base = %{invoiced: 0, exempt: 0, missing: 0, income: 0, missing_cents: 0, paid_reconciled: 0}

    Enum.reduce(transactions, base, fn transaction, summary ->
      status = status(transaction)
      summary = Map.update!(summary, status, &(&1 + 1))

      cond do
        status == :missing ->
          cents = transaction.amount |> IkeEmails.Money.cents_from_decimal() |> abs()
          Map.update!(summary, :missing_cents, &(&1 + cents))

        status in [:invoiced, :exempt] and Decimal.negative?(transaction.amount) ->
          Map.update!(summary, :paid_reconciled, &(&1 + 1))

        true ->
          summary
      end
    end)
  end

  @doc "Serialize reconciliation changes from the browser and external assistants."
  def lock_transaction!(scope, id) do
    Repo.one!(
      from t in Transaction,
        where: t.id == ^id and t.user_id == ^Scope.user_id(scope),
        lock: "FOR UPDATE"
    )
  end

  @doc """
  Marks a transaction as one that needs no invoice, optionally with the reason.
  A transaction that has invoices cannot be marked.
  """
  def mark_no_invoice(scope, transaction, note \\ nil)

  def mark_no_invoice(%Scope{} = scope, %Transaction{invoices: [_ | _]} = transaction, _note) do
    Scope.authorize!(scope, transaction)
    {:error, :has_invoices}
  end

  def mark_no_invoice(%Scope{} = scope, %Transaction{} = transaction, note) do
    Scope.authorize!(scope, transaction)

    Repo.transact(fn ->
      fresh = lock_transaction!(scope, transaction.id) |> Repo.preload(:invoices)
      if fresh.invoices != [], do: Repo.rollback(:has_invoices)

      with {:ok, transaction} <-
             fresh
             |> Transaction.no_invoice_changeset(%{no_invoice_note: note})
             |> Repo.update() do
        # What the month-close agent proposed is settled, whoever did it
        Repo.delete_all(from p in Proposal, where: p.transaction_id == ^transaction.id)
        {:ok, transaction}
      end
    end)
  end

  @doc """
  Takes the "needs no invoice" mark, and its reason, off a transaction.
  """
  def clear_no_invoice(%Scope{} = scope, %Transaction{} = transaction) do
    scope
    |> Scope.authorize!(transaction)
    |> Transaction.clear_no_invoice_changeset()
    |> Repo.update()
  end

  @doc """
  Stores a transaction of the user. Pushing one that is already stored is not an
  error: the stored transaction is returned as `:existing`, so the crawler can
  safely push a whole statement again.
  """
  def create_transaction(%Scope{} = scope, attrs) do
    changeset = Transaction.changeset(%Transaction{user_id: Scope.user_id(scope)}, attrs)

    with {:ok, transaction} <-
           Repo.insert(changeset, on_conflict: :nothing, conflict_target: @key) do
      case transaction.id do
        nil -> {:ok, :existing, get_by_key!(changeset)}
        _id -> {:ok, :created, transaction}
      end
    end
  end

  defp get_by_key!(changeset) do
    Repo.get_by!(Transaction, Enum.map(@key, &{&1, Ecto.Changeset.get_field(changeset, &1)}))
  end
end
