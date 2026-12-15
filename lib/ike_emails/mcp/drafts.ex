defmodule IkeEmails.MCP.Drafts do
  @moduledoc "PDF staging. Only the authenticated browser can retrieve a staged PDF."
  import Ecto.Query, except: [lock: 3]
  alias IkeEmails.{Accounts.Scope, Invoicing, MCP, Repo, Storage}
  alias MCP.{Draft, Ledger, OAuth}
  alias IkeEmailsWeb.Endpoint

  def prepare(c, filename, fields) do
    key = "drafts/#{c.user_id}/#{Ecto.UUID.generate()}.pdf"
    name = filename |> Path.basename() |> String.codepoints() |> Enum.take(255) |> Enum.join()

    draft =
      Repo.insert!(%Draft{
        connection_id: c.id,
        fields: fields,
        filename: name,
        object_key: key,
        upload_until: DateTime.add(MCP.now(), 600),
        expires_at: DateTime.add(MCP.now(), 7, :day)
      })

    receipt = %{"draft_id" => draft.id, "expires" => DateTime.to_unix(draft.upload_until)}
    {:ok, receipt, "/invoices"}
  end

  # Derive the capability again on a retry. The durable receipt holds no secret.
  def ticket(c, receipt) do
    token =
      Phoenix.Token.sign(Endpoint, "mcp upload", {c.id, receipt["draft_id"]},
        signed_at: receipt["expires"] - 600
      )

    {:ok,
     Map.merge(receipt, %{
       "upload_token" => token,
       "upload_url" => MCP.origin() <> "/mcp/upload",
       "method" => "PUT"
     })}
  end

  def authorize(token) do
    with {:ok, {cid, id}} <- Phoenix.Token.verify(Endpoint, "mcp upload", token, max_age: 600),
         %MCP.Connection{} = c <- Repo.one(OAuth.active(cid)),
         true <- OAuth.upload_allowed?(c),
         true <- Repo.exists?(uploadable(cid, id)) do
      {:ok, {cid, id}}
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp uploadable(cid, id) do
    from d in Draft,
      where:
        d.id == ^id and d.connection_id == ^cid and is_nil(d.closed_at) and is_nil(d.uploaded_at) and
          d.upload_until > ^MCP.now()
  end

  def upload({cid, id}, pdf) do
    with :ok <- Storage.check_pdf(pdf) do
      Repo.transact(
        fn ->
          with %MCP.Connection{} = c <- Repo.one(from c in OAuth.active(cid), lock: "FOR UPDATE"),
               true <- OAuth.upload_allowed?(c),
               %Draft{} = d <- Repo.one(from d in uploadable(cid, id), lock: "FOR UPDATE") do
            digest = :crypto.hash(:sha256, pdf) |> Base.encode16(case: :lower)

            if Repo.get_by(Invoicing.Invoice, user_id: c.user_id, file_sha256: digest) do
              {:error, :duplicate}
            else
              case Storage.put(d.object_key, pdf, "application/pdf") do
                :ok ->
                  uploaded = Repo.update!(Ecto.Changeset.change(d, uploaded_at: MCP.now()))

                  Repo.insert!(%MCP.Event{
                    connection_id: cid,
                    operation: "upload_pdf",
                    outcome: "saved",
                    path: draft_path(id)
                  })

                  {:ok, %{draft_id: id, version: version(uploaded)}}

                _ ->
                  {:error, :storage_unavailable}
              end
            end
          else
            _ -> {:error, :unauthorized}
          end
        end,
        timeout: 60_000
      )
    end
  end

  defp open(scope) do
    from d in Draft,
      join: c in assoc(d, :connection),
      where:
        c.user_id == ^Scope.user_id(scope) and is_nil(d.closed_at) and d.expires_at > ^MCP.now(),
      preload: [connection: c]
  end

  def list(scope, page) do
    Repo.all(from d in open(scope), order_by: [desc: d.id], limit: 51, offset: ^((page - 1) * 50))
  end

  def awaiting(scope),
    do: Repo.all(from d in open(scope), where: not is_nil(d.uploaded_at), order_by: [desc: d.id])

  def get(scope, id),
    do: Repo.one(from d in open(scope), where: d.id == ^id and not is_nil(d.uploaded_at))

  defp draft_path(id), do: "/invoices/drafts/#{id}"
  def version(d), do: Ledger.version({d.id, d.fields, d.uploaded_at})

  def info(d),
    do: %{
      id: d.id,
      filename: d.filename,
      fields: d.fields,
      source: d.connection.name,
      version: version(d),
      uploaded: not is_nil(d.uploaded_at),
      expires_at: d.expires_at,
      url: MCP.origin() <> if(d.uploaded_at, do: draft_path(d.id), else: "/invoices")
    }

  def lock(scope, id, expected) do
    case Repo.one(from d in open(scope), where: d.id == ^id, lock: fragment("FOR UPDATE OF ?", d)) do
      nil -> {:error, :not_found}
      d -> if version(d) == expected, do: {:ok, d}, else: {:error, :stale_version}
    end
  end

  def update(d, fields) do
    updated = Repo.update!(Ecto.Changeset.change(d, fields: Map.merge(d.fields, fields)))

    {:ok, %{draft_id: d.id, version: version(updated)},
     if(d.uploaded_at, do: draft_path(d.id), else: "/invoices")}
  end

  def review(scope, d, action) do
    Repo.transact(
      fn ->
        with {:ok, current} <- lock(scope, d.id, version(d)) do
          case action do
            :discard -> close(current)
            {:save, fields} -> finalize(scope, current, fields)
          end
        end
      end,
      timeout: 60_000
    )
  end

  def finalize(_, %{uploaded_at: nil}, _), do: {:error, :upload_required}

  def finalize(scope, d, changes) do
    fields = Map.merge(Ledger.fields(d.fields), changes)

    with {:ok, pdf} <- Storage.fetch(d.object_key),
         {:ok, invoice} <- Invoicing.create_invoice(scope, fields, pdf, d.filename),
         {:ok, _} <- close(d) do
      {:ok, invoice}
    end
  end

  defp close(d), do: d |> Ecto.Changeset.change(closed_at: MCP.now()) |> Repo.update()

  # Keep the row until storage acknowledges deletion. Failed deletes retry on the next sweep.
  def clean do
    expired =
      from d in Draft,
        where:
          not is_nil(d.closed_at) or d.expires_at <= ^MCP.now() or
            (is_nil(d.uploaded_at) and d.upload_until <= ^MCP.now())

    Repo.all(from d in expired, order_by: d.id, limit: 100)
    |> Enum.each(fn d ->
      Repo.transact(fn ->
        with %Draft{} = d <-
               Repo.one(from x in expired, where: x.id == ^d.id, lock: "FOR UPDATE SKIP LOCKED"),
             :ok <- Storage.delete(d.object_key) do
          Repo.delete(d)
        else
          _ -> {:error, :retry}
        end
      end)
    end)
  end
end
