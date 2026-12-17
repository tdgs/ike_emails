defmodule IkeEmailsWeb.InvoiceTransfer do
  @moduledoc "Single-use capability for a local file transfer, independent of OAuth tokens."
  import Plug.Conn
  alias IkeEmails.{Storage, MCP, MCP.Drafts}

  def call(%{method: "PUT"} = conn) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with true <- get_req_header(conn, "origin") in [[], [MCP.origin()]],
         ["Bearer " <> ticket] <- get_req_header(conn, "authorization"),
         {:ok, ref} <- Drafts.authorize(ticket) do
      if get_req_header(conn, "content-type") == ["application/pdf"] do
        case read_body(conn, length: Storage.max_pdf_bytes() + 1) do
          {:ok, pdf, conn} ->
            case Drafts.upload(ref, pdf) do
              {:ok, result} -> Phoenix.Controller.json(conn, result)
              {:error, :too_large} -> send_resp(conn, 413, "Too large")
              {:error, :duplicate} -> send_resp(conn, 409, "Duplicate invoice")
              {:error, :not_a_pdf} -> send_resp(conn, 422, "Invalid PDF")
              {:error, :unauthorized} -> send_resp(conn, 403, "Invalid upload")
              _ -> send_resp(conn, 503, "Storage unavailable")
            end

          {:more, _, conn} ->
            send_resp(conn, 413, "Too large")

          _ ->
            send_resp(conn, 400, "Incomplete upload")
        end
      else
        send_resp(conn, 415, "Expected application/pdf")
      end
    else
      _ -> send_resp(conn, 403, "Invalid upload")
    end
  end

  def call(conn), do: conn |> put_resp_header("allow", "PUT") |> send_resp(405, "")
end
