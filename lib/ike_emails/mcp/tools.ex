defmodule IkeEmails.MCP.Tools do
  @moduledoc "Catalog and wire boundary. Financial records never cross this boundary as structs."
  alias IkeEmails.MCP.{Maintenance, Monitoring, Operations}
  alias AttestoMCP.Server.{Content, Result}

  @id %{"type" => "integer", "minimum" => 1, "maximum" => 9_007_199_254_740_991}
  @text %{"type" => "string", "minLength" => 1, "maxLength" => 1000}
  @page %{"type" => "integer", "minimum" => 1, "maximum" => 1_000_000}
  @cents %{"type" => "integer", "minimum" => 0, "maximum" => 999_999_999_999_999}
  @month %{"type" => "string", "pattern" => "^[0-9]{4}-[0-9]{2}$"}
  @date %{"type" => "string", "format" => "date"}
  @currency %{"type" => "string", "pattern" => "^[A-Z]{3}$"}
  @filters %{
    "from" => @date,
    "to" => @date,
    "min_cents" => @cents,
    "max_cents" => @cents,
    "search" => @text
  }
  @bank Map.merge(@filters, %{
          "direction" => %{"enum" => ~w(all in out)},
          "status" => %{"enum" => ~w(all invoiced exempt missing income)}
        })
  @metadata %{
    "type" => "object",
    "additionalProperties" => false,
    "minProperties" => 1,
    "properties" => %{
      "issuer_name" => %{@text | "maxLength" => 255},
      "receiver_name" => %{"type" => "string", "maxLength" => 255},
      "issuer_vat" => %{"type" => "string", "maxLength" => 32},
      "receiver_vat" => %{"type" => "string", "maxLength" => 32},
      "currency" => @currency,
      "date" => @date,
      "number" => %{"type" => "string", "maxLength" => 64},
      "notes" => %{"type" => "string", "maxLength" => 5000},
      "amount_cents" => %{"type" => "integer", "minimum" => 1, "maximum" => 2_147_483_647}
    }
  }
  @transaction %{"transaction_id" => @id, "version" => @text}
  @draft %{"draft_id" => @id, "version" => @text}
  @decision %{"proposal_id" => @id, "version" => @text}
  @link Map.merge(@transaction, %{"invoice_id" => @id, "invoice_version" => @text})

  def definitions do
    [
      read(
        "search_transactions",
        "Bank history. Inclusive booking dates, unsigned EUR cent bounds. Missing means open expenses, income means open credits.",
        Map.merge(@bank, %{
          "page" => @page,
          "sort" => %{"enum" => ~w(newest oldest highest lowest)}
        }),
        []
      ),
      read(
        "transaction_totals",
        "All matching incoming, outgoing and net EUR cents, across every page.",
        @bank,
        []
      ),
      read(
        "get_transaction",
        "Get bank details, linked invoices, exemption, current version and pending proposal.",
        %{"transaction_id" => @id}
      ),
      read(
        "search_invoices",
        "Search stored invoice metadata by party or number, issue dates, currency, unsigned cents and attachment status.",
        Map.merge(@filters, %{
          "page" => @page,
          "currency" => @currency,
          "matched" => %{"type" => "boolean"}
        }),
        []
      ),
      read("get_invoice", "Stored invoice fields, version and linked transactions.", %{
        "invoice_id" => @id
      }),
      read(
        "find_matching_invoices",
        "Up to 20 candidates by original charge amount, unused first then nearest date. Check party too. Candidate references last 15 minutes.",
        %{"transaction_id" => @id, "search" => @text},
        ["transaction_id"]
      ),
      read(
        "get_month_summary",
        "Reconciliation progress, proposals and statement availability for YYYY-MM.",
        %{"month" => @month}
      ),
      read(
        "list_proposals",
        "Outstanding proposals with rationale, proposal version and review links for YYYY-MM.",
        %{"month" => @month, "page" => @page},
        ["month"]
      ),
      read(
        "list_statements",
        "Available statement months, newest first.",
        %{"page" => @page},
        []
      ),
      read("get_bank_sync_status", "Last stored sync status. Does not contact the bank.", %{}),
      prepare(
        "prepare_invoice_upload",
        "Stage invoice fields and obtain a one-use PUT URL and credential. Within 10 min send raw application/pdf up to #{IkeEmails.Storage.max_pdf_bytes()} bytes with Authorization Bearer upload_token. Keep credential private.",
        %{"filename" => @text, "fields" => @metadata}
      ),
      tool(
        "list_invoice_drafts",
        "List pending invoice uploads with their status and versions.",
        "ledger:prepare",
        %{"page" => @page},
        [],
        false
      ),
      prepare(
        "update_invoice_draft",
        "Patch draft fields from list_invoice_drafts.",
        Map.put(@draft, "fields", @metadata)
      ),
      prepare(
        "propose_invoice_match",
        "Suggest a returned candidate for user review. Use the transaction version.",
        Map.merge(@transaction, %{"candidate" => @text, "rationale" => @text})
      ),
      prepare(
        "propose_no_invoice",
        "Suggest an exemption with a reason for review.",
        Map.merge(@transaction, %{"note" => @text, "rationale" => @text})
      ),
      write(
        "finalize_invoice_draft",
        "Save an uploaded and complete draft as an invoice.",
        @draft
      ),
      write(
        "update_invoice",
        "Patch stored invoice fields using its latest version. PDF is unchanged.",
        %{"invoice_id" => @id, "version" => @text, "fields" => @metadata}
      ),
      write(
        "attach_invoice",
        "Link invoice and transaction, clearing any exemption or proposal. Use transaction version and invoice_version.",
        @link
      ),
      write(
        "detach_invoice",
        "Remove one payment association using transaction version and invoice_version.",
        @link
      ),
      write(
        "mark_no_invoice",
        "Exempt an unlinked transaction with a reason using its version.",
        Map.put(@transaction, "note", @text)
      ),
      write(
        "clear_no_invoice",
        "Remove an exemption using the transaction version.",
        @transaction
      ),
      write(
        "approve_proposal",
        "Apply a local proposal using its proposal version. Elorus imports require the browser.",
        @decision
      ),
      write(
        "reject_proposal",
        "Reject a pending proposal using its proposal version.",
        @decision
      ),
      tool(
        "list_users",
        "Admin only. Accounts with their roles, by email, 50 per page.",
        "admin:read",
        %{"page" => @page},
        [],
        false
      ),
      tool(
        "list_pending_invitations",
        "Admin only. Unused invitations that have not expired, with their expiry. Setup links cannot be read again.",
        "admin:read",
        %{},
        [],
        false
      ),
      tool(
        "create_invitation",
        "Admin only. Create a setup link for a new user. No email is sent. The link works once, expires in 24 hours and lets its holder set the password: show it only to the user you are helping. Inviting the same address again replaces the previous link. A retry with the same idempotency_key returns the same link. invalid_invitation means that link was used, replaced or expired: a new idempotency_key makes a new link. invalid_fields means the email is malformed or already has an account.",
        "admin:invite",
        %{"email" => %{@text | "maxLength" => 160}},
        ["email"],
        true
      )
    ]
  end

  defp read(name, desc, fields, required \\ nil),
    do: tool(name, desc, "ledger:read", fields, required || Map.keys(fields), false)

  defp prepare(name, desc, fields),
    do: tool(name, desc, "ledger:prepare", fields, Map.keys(fields), true)

  defp write(name, desc, fields),
    do: tool(name, desc, "ledger:write", fields, Map.keys(fields), true)

  defp tool(name, desc, scope, props, required, write?) do
    {props, required} =
      if write? do
        {Map.put(props, "idempotency_key", %{
           "type" => "string",
           "minLength" => 1,
           "maxLength" => 128,
           "description" => "Unique per edit, reused for identical retries."
         }), ["idempotency_key" | required]}
      else
        {props, required}
      end

    scopes = IkeEmails.MCP.OAuth.required(scope)

    {name,
     %{
       description: desc,
       required_scopes: scopes,
       input_schema: %{
         "type" => "object",
         "properties" => props,
         "required" => Enum.sort(required),
         "additionalProperties" => false
       },
       annotations: %{
         "readOnlyHint" => not write?,
         "destructiveHint" => scope in ["ledger:write", "admin:invite"],
         "openWorldHint" => false,
         "idempotentHint" => true
       },
       handler: fn args, ctx ->
         Monitoring.tool(name, ctx.principal.user_id, write?, fn ->
           result =
             if Maintenance.allow?(ctx.principal.id, 120),
               do: Operations.call(ctx.principal, scopes, name, args, write?),
               else: {:error, :rate_limited}

           result |> Monitoring.result() |> encode(ctx)
         end)
       end
     }}
  end

  defp encode({:ok, data}, ctx) do
    json = Jason.encode!(data)

    {:ok,
     Result.tool_from_context(Content.text(json), ctx, structured_content: Jason.decode!(json))}
  end

  defp encode({:error, code}, ctx) do
    text = Atom.to_string(code)

    {:ok,
     Result.tool_from_context(Content.text(text), ctx,
       is_error: true,
       structured_content: %{"error" => text}
     )}
  end
end
