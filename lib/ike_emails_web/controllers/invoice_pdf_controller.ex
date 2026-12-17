defmodule IkeEmailsWeb.InvoicePdfController do
  use IkeEmailsWeb, :controller

  alias IkeEmails.Invoicing

  def draft(conn, %{"id" => id}) do
    with true <- IkeEmails.MCP.enabled?(),
         {n, ""} when n > 0 and n <= 9_223_372_036_854_775_807 <- Integer.parse(id),
         %IkeEmails.MCP.Draft{} = d <- IkeEmails.MCP.Drafts.get(conn.assigns.current_scope, n) do
      redirect(conn, external: IkeEmails.Storage.presigned_url(d.object_key, 300))
    else
      _ -> send_resp(conn, 404, "Not found")
    end
  end

  @doc """
  The PDFs are in S3: send the browser there with a link that expires.
  """
  def show(conn, %{"id" => id}) do
    invoice = Invoicing.get_invoice!(conn.assigns.current_scope, id)
    redirect(conn, external: Invoicing.pdf_url(invoice))
  end
end
