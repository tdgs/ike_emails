defmodule IkeEmailsWeb.TransactionExportController do
  use IkeEmailsWeb, :controller

  alias IkeEmails.Bank.Csv
  alias IkeEmails.Banking
  alias IkeEmails.Banking.TransactionFilter
  alias IkeEmails.Repo

  def create(conn, _params) do
    case TransactionFilter.parse(conn.body_params["filters"]) do
      {:ok, filters} -> download(conn, filters)
      {:error, reason} -> conn |> put_status(:bad_request) |> text(reason)
    end
  end

  defp download(conn, filters) do
    query = Banking.export_transactions(conn.assigns.current_scope, filters)
    filename = "transactions-#{Date.utc_today()}.csv"

    conn =
      conn
      |> put_resp_content_type("text/csv")
      |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
      |> put_resp_header("cache-control", "private, no-store")
      |> send_chunked(200)

    {:ok, conn} =
      Repo.transact(fn ->
        chunks =
          query
          |> Repo.stream(max_rows: 500)
          |> Stream.map(&Csv.encode_transaction/1)
          |> Stream.chunk_every(250)

        result =
          Stream.concat([Csv.header()], chunks)
          |> Enum.reduce_while(conn, fn data, conn ->
            case chunk(conn, data) do
              {:ok, conn} -> {:cont, conn}
              {:error, _closed} -> {:halt, conn}
            end
          end)

        {:ok, result}
      end)

    conn
  end
end
