defmodule IkeEmails.Bank.Import do
  @moduledoc """
  Persist only verified rows, using the same scoped writes as the crawler API.
  The result is safe to store and show even when the bank stopped the crawl.
  """
  require Logger

  alias IkeEmails.Bank.Sync
  alias IkeEmails.Banking
  alias IkeEmails.Statements

  def run(scope, credentials) do
    case Sync.crawl(credentials) do
      {:ok, crawl} ->
        save(scope, crawl)

      {:error, reason} ->
        # The reasons hold nothing of the bank or of the credentials, see IkeEmails.Bank.Sync
        Logger.warning("Bank sync failed: #{inspect(reason)}")
        %{"outcome" => "failed", "error" => error_code(reason)}
    end
  end

  defp save(scope, crawl) do
    counts =
      Enum.reduce(crawl.rows, %{"created" => 0, "existing" => 0, "invalid" => 0}, fn row,
                                                                                     counts ->
        key =
          case Banking.create_transaction(scope, row) do
            {:ok, :created, _} -> "created"
            {:ok, :existing, _} -> "existing"
            {:error, _} -> "invalid"
          end

        Map.update!(counts, key, &(&1 + 1))
      end)

    {statement, month} = store_pdf(scope, crawl)

    partial =
      crawl.stopped != nil or crawl.skipped != [] or crawl.rejected != [] or
        counts["invalid"] > 0 or statement in ["failed", "storage_failed"]

    Map.merge(counts, %{
      "outcome" => if(partial, do: "partial", else: "success"),
      "skipped" => length(crawl.skipped),
      "rejected" => length(crawl.rejected),
      "statement" => statement,
      "month" => month,
      "error" => if(crawl.stopped, do: "stopped")
    })
  end

  defp store_pdf(_scope, %{statement: nil, statement_status: status}),
    do: {Atom.to_string(status), nil}

  defp store_pdf(scope, %{statement: file}) do
    case Statements.put_statement(scope, file.month, file.pdf, file.file_name) do
      {:ok, outcome, _} -> {Atom.to_string(outcome), file.month}
      {:error, _} -> {"storage_failed", file.month}
    end
  end

  defp error_code({:open, _}), do: "browser"
  defp error_code({:login, :bad_credentials}), do: "credentials"
  defp error_code({:login, :session_in_use}), do: "busy"
  defp error_code({:login, {:challenge, _}}), do: "challenge"
  defp error_code({:login, :timeout}), do: "timeout"
  defp error_code({:login, _}), do: "login"

  defp error_code({:statements, reason}) when reason in [:mismatch, :balances_missing],
    do: "balance"

  defp error_code(_), do: "read"
end
