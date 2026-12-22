defmodule IkeEmails.MCP.Ledger do
  @moduledoc "Bounded queries, public projections and edit preconditions for stored records."
  import Ecto.Query
  alias IkeEmails.{Accounts, Accounts.Scope, Banking, Invoicing, Money, MCP, Repo, Statements}
  alias Banking.TransactionFilter
  alias IkeEmails.MonthClose.Proposal

  def read(scope, _, "search_transactions", p) do
    with {:ok, filters} <- filters(p) do
      data = Banking.paginate_transactions(scope, %{filters | page: page(p)})
      rows = data.transactions |> Repo.preload(:proposal) |> Enum.map(&transaction/1)

      {:ok,
       %{page: data.page, pages: data.pages, transactions: rows, totals: totals(data.totals)}}
    end
  end

  def read(scope, _, "transaction_totals", p) do
    with {:ok, filters} <- filters(p),
         do: {:ok, totals(Banking.transaction_totals(scope, filters))}
  end

  def read(scope, _, "get_transaction", p) do
    t = fetch_transaction(scope, p["transaction_id"])

    details =
      Map.take(t, [
        :value_date,
        :branch,
        :conversion_details,
        :additional_information,
        :sender_details,
        :no_invoice_note
      ])

    {:ok,
     Map.merge(
       transaction(t),
       Map.merge(details, %{
         bank_reference: t.transaction_id,
         invoices: Enum.map(t.invoices, &invoice_fields/1),
         proposal: t.proposal && proposal(t.proposal, t)
       })
     )}
  end

  def read(scope, _, "search_invoices", p) do
    with {:ok, filters} <- filters(p) do
      invoices = Invoicing.invoice_page(scope, filters, p["currency"], p["matched"], page(p))
      paged(invoices, page(p), &invoice/1)
    end
  end

  def read(scope, _, "get_invoice", p) do
    i = Invoicing.get_invoice!(scope, p["invoice_id"])
    {:ok, Map.merge(invoice(i), Map.take(i, [:issuer_vat, :receiver_vat, :notes]))}
  end

  def read(scope, connection, "find_matching_invoices", p) do
    t = fetch_transaction(scope, p["transaction_id"])

    candidates =
      for i <- Invoicing.suggest_invoices(scope, t, p["search"]) do
        ref =
          Phoenix.Token.sign(
            IkeEmailsWeb.Endpoint,
            "invoice candidate",
            {connection.id, t.id, i.id, invoice_version(i)}
          )

        Map.merge(invoice(i), %{candidate: ref, same_amount: Invoicing.same_amount?(i, t)})
      end

    {:ok, %{version: transaction_version(t), candidates: candidates}}
  end

  def read(scope, _, name, %{"month" => str} = p)
      when name in ["get_month_summary", "list_proposals"] do
    case Statements.Statement.parse_month(str) do
      {:ok, month} when month.year > 0 -> month(scope, name, month, page(p))
      _ -> {:error, :invalid_month}
    end
  end

  def read(scope, _, "list_statements", p) do
    rows =
      Repo.all(
        from s in Statements.Statement,
          where: s.user_id == ^Scope.user_id(scope),
          order_by: [desc: s.month],
          limit: 51,
          offset: ^((page(p) - 1) * 50)
      )

    paged(rows, page(p), fn s -> %{id: s.id, month: label(s.month), updated_at: s.updated_at} end)
  end

  def read(scope, _, "get_bank_sync_status", _) do
    status = IkeEmails.Bank.SyncRunner.status(scope)

    {:ok,
     %{
       running: not is_nil(status.run_id),
       started_at: status.started_at,
       completed_at: status.completed_at,
       last_result: status.last_result
     }}
  end

  def read(scope, _, "list_invoice_drafts", p) do
    paged(MCP.Drafts.list(scope, page(p)), page(p), &MCP.Drafts.info/1)
  end

  def read(scope, _, "list_users", p), do: Accounts.paginate_users(scope, page(p))

  def read(scope, _, "list_pending_invitations", _) do
    with {:ok, invitations} <- Accounts.list_pending_invitations(scope),
         do: {:ok, %{invitations: invitations}}
  end

  defp month(scope, "get_month_summary", date, _) do
    rows = Banking.list_transactions_for_month(scope, date.year, date.month)
    summary = Banking.month_summary(rows)

    {:ok,
     Map.merge(summary, %{
       month: label(date),
       transactions: length(rows),
       proposals: Enum.count(rows, & &1.proposal),
       statement_available: not is_nil(Statements.get_statement(scope, date)),
       currency: "EUR",
       url: MCP.origin() <> path(date)
     })}
  end

  defp month(scope, "list_proposals", date, page) do
    rows =
      Repo.all(
        from p in Proposal,
          join: t in assoc(p, :transaction),
          where:
            p.user_id == ^Scope.user_id(scope) and t.user_id == ^Scope.user_id(scope) and
              t.date >= ^date and t.date <= ^Date.end_of_month(date),
          order_by: [asc: t.date, asc: t.id],
          preload: [:connection, invoice: :transactions, transaction: :invoices],
          limit: 51,
          offset: ^((page - 1) * 50)
      )

    paged(rows, page, fn p -> proposal(p, %{p.transaction | proposal: p}) end)
  end

  defp page(p), do: Map.get(p, "page", 1)

  defp paged(rows, page, fun),
    do:
      {:ok,
       %{items: rows |> Enum.take(50) |> Enum.map(fun), page: page, has_more: length(rows) > 50}}

  defp filters(p) do
    p = p |> Map.put("min", input(p["min_cents"])) |> Map.put("max", input(p["max_cents"]))

    case TransactionFilter.parse(p) do
      {:ok, _} = result -> result
      _ -> {:error, :invalid_filters}
    end
  end

  defp input(nil), do: nil
  defp input(cents), do: Money.format_input(cents)

  def fields(%{"amount_cents" => cents} = fields),
    do: fields |> Map.delete("amount_cents") |> Map.put("amount_input", input(cents))

  def fields(fields), do: fields

  defp totals(data),
    do: %{
      count: data.count,
      incoming_cents: data.incoming,
      outgoing_cents: data.outgoing,
      net_cents: data.net,
      currency: "EUR"
    }

  defp label(date), do: Calendar.strftime(date, "%Y-%m")
  def path(date), do: "/?month=" <> label(date)
  def invoice_path(id), do: "/invoices/#{id}/edit"

  def fetch_transaction(scope, id),
    do:
      Banking.get_transaction!(scope, id)
      |> Repo.preload(proposal: [:connection, invoice: :transactions])

  defp transaction(t),
    do: %{
      id: t.id,
      date: t.date,
      description: t.description,
      amount_cents: Money.cents_from_decimal(t.amount),
      currency: "EUR",
      status: Banking.status(t),
      version: transaction_version(t),
      invoice_ids: ids(t.invoices),
      url: MCP.origin() <> path(t.date) <> "#transactions-#{t.id}"
    }

  defp invoice_fields(i),
    do: Map.take(i, [:id, :date, :currency, :number, :amount_cents, :issuer_name, :receiver_name])

  defp invoice(i),
    do:
      Map.merge(invoice_fields(i), %{
        transaction_ids: ids(i.transactions),
        version: invoice_version(i),
        url: MCP.origin() <> invoice_path(i.id)
      })

  defp proposal(p, t),
    do: %{
      id: p.id,
      transaction_id: t.id,
      kind: p.kind,
      invoice_id: p.invoice_id,
      note: p.note,
      rationale: p.rationale,
      source: if(p.connection, do: p.connection.name, else: "IkeEmails"),
      version: proposal_version(p, t),
      url: MCP.origin() <> path(t.date) <> "#proposal-#{t.id}"
    }

  defp ids(rows), do: Enum.sort(Enum.map(rows, & &1.id))
  def digest(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
  def version(term), do: Base.url_encode64(digest(term), padding: false)

  def transaction_version(t),
    do:
      version(
        {t.id, t.no_invoice, t.no_invoice_note, ids(t.invoices), t.proposal && t.proposal.id}
      )

  def invoice_version(i),
    do: version({invoice_fields(i), i.issuer_vat, i.receiver_vat, i.notes, ids(i.transactions)})

  def proposal_version(p, t),
    do: version({p.id, transaction_version(t), p.invoice && invoice_version(p.invoice)})
end
