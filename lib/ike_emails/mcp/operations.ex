defmodule IkeEmails.MCP.Operations do
  @moduledoc """
  Recheck the live grant and scope even after protocol authorization. A write,
  its receipt and its audit event commit together. Only hashes and public IDs
  are stored for retries, never the arguments, upload token or financial data.
  """
  import Ecto.Query
  alias IkeEmails.{Accounts, Accounts.Scope, Banking, Invoicing, MCP, MonthClose, Repo}
  alias MCP.{Connection, Drafts, Event, Invitations, Ledger, OAuth}
  alias MonthClose.Proposal

  def call(principal, required, name, args, write?) do
    with %Connection{} = c <- Repo.one(OAuth.active(principal.id)),
         true <- c.user_id == principal.user_id and c.client_id == principal.client_id,
         scope = Scope.for_user(Accounts.get_user!(c.user_id)),
         true <- required -- OAuth.available(c.scopes, scope) == [] do
      if write? do
        mutate(scope, c, required, name, args)
      else
        Repo.update_all(from(g in Connection, where: g.id == ^c.id),
          set: [last_used_at: MCP.now()]
        )

        Ledger.read(scope, c, name, args)
      end
    else
      _ -> {:error, :forbidden}
    end
  rescue
    Ecto.NoResultsError -> {:error, :not_found}
    Ecto.StaleEntryError -> {:error, :stale_version}
  end

  defp mutate(scope, c, required, name, args) do
    key = Ledger.digest(Map.fetch!(args, "idempotency_key"))
    hash = Ledger.digest({name, args})

    result =
      Repo.transact(
        fn ->
          # Serialize duplicate calls across sessions before reading the receipt.
          try do
            grant = Repo.one!(from g in OAuth.active(c.id), lock: "FOR UPDATE")
            scope = recheck_admin(scope, grant, required)

            case Repo.get_by(Event, connection_id: grant.id, key_hash: key) do
              %Event{request_hash: ^hash, receipt: receipt} ->
                {:ok, receipt}

              %Event{} ->
                {:error, :key_reused}

              nil ->
                with {:ok, receipt, path} <- edit(scope, grant, name, args) do
                  Repo.insert!(%Event{
                    connection_id: grant.id,
                    key_hash: key,
                    request_hash: hash,
                    operation: name,
                    outcome: "saved",
                    path: path,
                    receipt: receipt
                  })

                  Repo.update_all(from(g in Connection, where: g.id == ^c.id),
                    set: [last_used_at: MCP.now()]
                  )

                  {:ok, receipt}
                end
            end
          rescue
            Ecto.NoResultsError -> {:error, :not_found}
            Ecto.StaleEntryError -> {:error, :stale_version}
          end
        end,
        timeout: 60_000
      )

    case result do
      {:ok, receipt} when name == "prepare_invoice_upload" ->
        Drafts.ticket(c, receipt)

      {:ok, receipt} when name == "create_invitation" ->
        Invitations.ticket(c, args["idempotency_key"], receipt)

      {:ok, _} = ok ->
        ok

      {:error, reason} ->
        code = error(reason)
        Repo.insert!(%Event{connection_id: c.id, operation: name, outcome: Atom.to_string(code)})
        {:error, code}
    end
  end

  # The user may have lost the admin role during the wait for the grant. The lock
  # holds off Accounts.set_user_admin/3 until the commit. It is taken after the grant,
  # and set_user_admin/3 never locks a grant, so the two cannot deadlock.
  defp recheck_admin(scope, grant, required) do
    if Enum.any?(required, &String.starts_with?(&1, "admin:")) do
      user = Repo.one!(from u in Accounts.User, where: u.id == ^grant.user_id, lock: "FOR SHARE")
      scope = Scope.for_user(user)

      if required -- OAuth.available(grant.scopes, scope) == [],
        do: scope,
        else: Repo.rollback(:forbidden)
    else
      scope
    end
  end

  defp error(%Ecto.Changeset{}), do: :invalid_fields
  defp error({:duplicate, _}), do: :duplicate_invoice
  defp error({:storage, _}), do: :storage_unavailable
  defp error(code) when is_atom(code), do: code
  defp error(_), do: :failed

  defp edit(_scope, c, "prepare_invoice_upload", p) do
    Drafts.prepare(c, p["filename"], p["fields"])
  end

  defp edit(scope, c, "create_invitation", p),
    do: Invitations.create(scope, c, p["idempotency_key"], p["email"])

  defp edit(scope, _c, name, %{"draft_id" => id} = p) do
    with {:ok, d} <- Drafts.lock(scope, id, p["version"]) do
      case name do
        "update_invoice_draft" ->
          Drafts.update(d, p["fields"])

        "finalize_invoice_draft" ->
          with {:ok, i} <- Drafts.finalize(scope, d, %{}), do: invoice_receipt(i)
      end
    end
  end

  defp edit(scope, _, "update_invoice", p) do
    i = lock_invoice(scope, p["invoice_id"])

    with :ok <- check(p["version"], Ledger.invoice_version(i)),
         {:ok, updated} <- Invoicing.update_invoice(scope, i, Ledger.fields(p["fields"])) do
      invoice_receipt(updated)
    end
  end

  defp edit(scope, _, name, %{"proposal_id" => id} = p) do
    with %Proposal{} = proposal <- MonthClose.get_proposal(scope, id),
         t = locked(scope, proposal.transaction_id),
         %Proposal{id: ^id} = current <- t.proposal,
         current = lock_target(scope, current),
         :ok <- check(p["version"], Ledger.proposal_version(current, t)),
         :ok <- decide(scope, name, current) do
      {:ok, %{transaction_id: t.id, proposal_id: id}, Ledger.path(t.date)}
    else
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  defp edit(scope, c, name, %{"transaction_id" => id} = p) do
    t = locked(scope, id)

    with :ok <- check(p["version"], Ledger.transaction_version(t)),
         {:ok, receipt} <- change(scope, c, name, t, p) do
      {:ok, Map.put(receipt, :transaction_id, id), Ledger.path(t.date) <> "#transactions-#{id}"}
    end
  end

  defp locked(scope, id) do
    Banking.lock_transaction!(scope, id)

    Repo.one(
      from p in Proposal,
        where: p.transaction_id == ^id and p.user_id == ^Scope.user_id(scope),
        lock: "FOR UPDATE"
    )

    Ledger.fetch_transaction(scope, id)
  end

  defp lock_target(scope, %Proposal{kind: :attach} = p),
    do: %{p | invoice: lock_invoice(scope, p.invoice_id)}

  defp lock_target(_, p), do: p

  defp lock_invoice(scope, id) do
    Repo.one!(
      from i in Invoicing.Invoice,
        where: i.id == ^id and i.user_id == ^Scope.user_id(scope),
        lock: "FOR UPDATE",
        preload: :transactions
    )
  end

  defp check(value, value), do: :ok
  defp check(_, _), do: {:error, :stale_version}
  defp invoice_receipt(i), do: {:ok, %{invoice_id: i.id}, Ledger.invoice_path(i.id)}
  defp decide(scope, "reject_proposal", p), do: MonthClose.reject(scope, p)
  defp decide(_, "approve_proposal", %{kind: :import_elorus}), do: {:error, :browser_required}
  defp decide(scope, "approve_proposal", p), do: MonthClose.approve(scope, p)

  defp change(scope, _, name, t, p) when name in ["attach_invoice", "detach_invoice"] do
    invoice = lock_invoice(scope, p["invoice_id"])

    with :ok <- check(p["invoice_version"], Ledger.invoice_version(invoice)),
         :ok <-
           if(name == "attach_invoice",
             do: Invoicing.attach(scope, invoice, t),
             else: Invoicing.detach(scope, invoice, t)
           ) do
      {:ok, %{invoice_id: invoice.id}}
    end
  end

  defp change(scope, _, "mark_no_invoice", t, p) do
    if String.trim(p["note"]) == "" do
      {:error, :reason_required}
    else
      with {:ok, _} <- Banking.mark_no_invoice(scope, t, p["note"]), do: {:ok, %{}}
    end
  end

  defp change(scope, _, "clear_no_invoice", t, _) do
    with {:ok, _} <- Banking.clear_no_invoice(scope, t), do: {:ok, %{}}
  end

  defp change(scope, c, name, t, p)
       when name in ["propose_invoice_match", "propose_no_invoice"] do
    if t.proposal || Banking.status(t) not in [:missing, :income] do
      {:error, :conflict}
    else
      with {:ok, target} <- target(scope, c, t, p) do
        %Proposal{user_id: c.user_id, transaction_id: t.id, connection_id: c.id}
        |> struct!(target)
        |> Proposal.changeset(%{kind: target.kind, rationale: p["rationale"], note: p["note"]})
        |> Ecto.Changeset.unique_constraint(:transaction_id)
        |> Repo.insert()
        |> case do
          {:ok, row} -> {:ok, %{proposal_id: row.id}}
          {:error, _} -> {:error, :invalid_proposal}
        end
      end
    end
  end

  defp target(scope, c, t, %{"candidate" => token}) do
    with {:ok, {cid, tid, id, version}} <-
           Phoenix.Token.verify(IkeEmailsWeb.Endpoint, "invoice candidate", token, max_age: 900),
         true <- cid == c.id and tid == t.id,
         i = lock_invoice(scope, id),
         true <- Ledger.invoice_version(i) == version do
      {:ok, %{kind: :attach, invoice_id: id}}
    else
      _ -> {:error, :invalid_candidate}
    end
  end

  defp target(_, _, _, %{"note" => note}) do
    if String.trim(note) == "", do: {:error, :reason_required}, else: {:ok, %{kind: :no_invoice}}
  end
end
