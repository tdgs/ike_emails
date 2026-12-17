defmodule IkeEmailsWeb.ReconciliationLive do
  @moduledoc """
  Reconcile a month or browse all transactions with the same invoice and exemption actions.
  """

  use IkeEmailsWeb, :live_view

  require Logger

  import IkeEmailsWeb.InvoiceComponents

  alias IkeEmails.Banking
  alias IkeEmails.Elorus
  alias IkeEmails.InvoiceExtractor
  alias IkeEmails.Invoicing
  alias IkeEmails.Money
  alias IkeEmails.MonthClose
  alias IkeEmails.Settings
  alias IkeEmails.Statements
  alias IkeEmailsWeb.BankSync
  alias IkeEmailsWeb.InvoiceUpload
  alias IkeEmailsWeb.TransactionHistory

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> BankSync.init()
     |> assign(:page_title, "Reconciliation")
     |> assign(:transaction, nil)
     |> assign(:months, [])
     |> assign(:summary, nil)
     |> assign(:duplicate, nil)
     |> assign(:pdf_error, nil)
     |> assign(:suggestion_search, "")
     |> assign(:elorus_unlocking?, false)
     |> assign(:extract_configured?, InvoiceExtractor.configured?())
     |> assign(:extracting?, false)
     |> assign(:extract_error, nil)
     |> assign(:month_close_configured?, MonthClose.configured?())
     |> assign(:month_close_task, nil)
     |> stream(:transactions, [])
     |> stream(:suggestions, [])
     |> reset_elorus()
     |> InvoiceUpload.allow()}
  end

  @impl true
  def handle_params(params, _uri, %{assigns: %{live_action: :transactions}} = socket) do
    socket =
      case params["attach"] do
        nil -> open_transaction(socket, :index, %{})
        id -> open_transaction(socket, :attach, %{"id" => id})
      end

    month =
      if transaction = socket.assigns.transaction, do: Date.beginning_of_month(transaction.date)

    {:noreply,
     socket |> assign(page_title: "Transactions", month: month) |> TransactionHistory.init()}
  end

  def handle_params(params, _uri, socket) do
    socket = open_transaction(socket, socket.assigns.live_action, params)
    month = month_from(socket.assigns.current_scope, params["month"], socket.assigns.transaction)

    {:noreply, socket |> assign(:page_title, "Reconciliation") |> load_month(month)}
  end

  defp open_transaction(socket, :attach, %{"id" => id}) do
    transaction = Banking.get_transaction!(socket.assigns.current_scope, id)
    prefill = Invoicing.new_invoice_for(transaction)

    socket
    |> assign(:transaction, transaction)
    |> assign(:prefill, prefill)
    |> assign(:duplicate, nil)
    |> assign(:pdf_error, nil)
    |> assign(:suggestion_search, "")
    |> InvoiceUpload.assign_form(Invoicing.change_invoice(prefill))
    |> load_suggestions()
    |> reset_elorus()
    |> InvoiceUpload.reset_extract()
  end

  defp open_transaction(socket, _action, _params) do
    socket |> assign(:transaction, nil) |> reset_elorus() |> InvoiceUpload.reset_extract()
  end

  defp month_from(scope, param, transaction) do
    with param when is_binary(param) <- param,
         {:ok, date} <- Date.from_iso8601(param <> "-01") do
      date
    else
      _ -> default_month(scope, transaction)
    end
  end

  defp default_month(_scope, %{date: date}), do: Date.beginning_of_month(date)

  defp default_month(scope, nil) do
    case Banking.months_with_transactions(scope) do
      [latest | _] -> latest
      [] -> Date.beginning_of_month(Date.utc_today())
    end
  end

  defp load_month(socket, month) do
    scope = socket.assigns.current_scope
    transactions = Banking.list_transactions_for_month(scope, month.year, month.month)

    socket
    |> assign(:month, month)
    |> assign(:statement, Statements.get_statement(scope, month))
    |> assign(:months, Banking.months_with_transactions(scope))
    |> assign(:summary, Banking.month_summary(transactions))
    |> stream(:transactions, transactions, reset: true)
  end

  defp refresh(%{assigns: %{live_action: :transactions}} = socket),
    do: TransactionHistory.refresh(socket)

  defp refresh(socket), do: load_month(socket, socket.assigns.month)

  defp load_suggestions(socket) do
    suggestions =
      Invoicing.suggest_invoices(
        socket.assigns.current_scope,
        socket.assigns.transaction,
        socket.assigns.suggestion_search
      )

    stream(socket, :suggestions, suggestions, reset: true)
  end

  # What the panel knows of Elorus. A search that is still running is forgotten,
  # and its result ignored when it arrives, see handle_info/2. An import is not:
  # it goes on whatever panel is open, and says how it ended when it is done.
  # Whether Elorus is set up and unlocked is asked again each time, so that it is
  # never older than the panel.
  defp reset_elorus(socket) do
    task =
      case socket.assigns[:elorus_task] do
        %{action: :import} = import -> import
        _search_or_none -> nil
      end

    socket
    |> assign(:elorus_state, elorus_state(socket.assigns.current_scope))
    |> assign(:elorus_task, task)
    |> assign(:elorus_loaded?, false)
    |> assign(:elorus_error, nil)
    |> assign(:elorus_by_id, %{})
    |> assign(:elorus_stored, MapSet.new())
    |> stream(:elorus_invoices, [], reset: true)
  end

  ## Events

  @impl true
  def handle_event("bank:" <> event, params, socket), do: BankSync.event(event, params, socket)

  def handle_event("filter_transactions", %{"filters" => params}, socket),
    do: {:noreply, TransactionHistory.filter(socket, params)}

  def handle_event("clear_filters", _, socket),
    do: {:noreply, TransactionHistory.filter(socket, %{})}

  def handle_event("transaction_page", %{"page" => page}, socket),
    do: {:noreply, TransactionHistory.page(socket, page)}

  def handle_event("jump", %{"month" => month}, socket) do
    {:noreply, push_patch(socket, to: ~p"/?month=#{month}")}
  end

  def handle_event("mark_no_invoice", %{"exempt" => %{"id" => id, "note" => note}}, socket) do
    scope = socket.assigns.current_scope
    transaction = Banking.get_transaction!(scope, id)

    case Banking.mark_no_invoice(scope, transaction, note) do
      {:ok, _transaction} ->
        {:noreply, refresh(socket)}

      {:error, :has_invoices} ->
        {:noreply, socket |> put_flash(:error, "That transaction has invoices.") |> refresh()}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "The reason is too long.")}
    end
  end

  def handle_event("clear_no_invoice", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    {:ok, _transaction} =
      scope |> Banking.get_transaction!(id) |> then(&Banking.clear_no_invoice(scope, &1))

    {:noreply, refresh(socket)}
  end

  def handle_event(
        "detach",
        %{"invoice-id" => invoice_id, "transaction-id" => transaction_id},
        socket
      ) do
    scope = socket.assigns.current_scope

    :ok =
      Invoicing.detach(
        scope,
        Invoicing.get_invoice!(scope, invoice_id),
        Banking.get_transaction!(scope, transaction_id)
      )

    {:noreply, refresh(socket)}
  end

  def handle_event("validate", %{"invoice" => params}, socket),
    do: {:noreply, InvoiceUpload.validate(socket, socket.assigns.prefill, params)}

  def handle_event("cancel-upload", %{"ref" => ref}, socket),
    do: {:noreply, InvoiceUpload.cancel(socket, ref)}

  def handle_event("extract", _params, socket),
    do: {:noreply, InvoiceUpload.extract(socket, socket.assigns.prefill)}

  def handle_event("save", %{"invoice" => params}, socket) do
    %{prefill: prefill, transaction: transaction, month: month} = socket.assigns
    opts = [transaction_ids: [transaction.id]]

    {:noreply,
     InvoiceUpload.create(
       socket,
       prefill,
       params,
       opts,
       list_path(socket.assigns.live_action, month)
     )}
  end

  def handle_event("attach_existing", %{"id" => invoice_id}, socket) do
    scope = socket.assigns.current_scope
    invoice = Invoicing.get_invoice!(scope, invoice_id)
    :ok = Invoicing.attach(scope, invoice, socket.assigns.transaction)

    {:noreply,
     socket
     |> put_flash(:info, "Invoice attached.")
     |> push_patch(to: list_path(socket.assigns.live_action, socket.assigns.month))}
  end

  # The field sends what is pending when it loses focus, which can be after the
  # panel was closed
  def handle_event("search_suggestions", _params, %{assigns: %{transaction: nil}} = socket) do
    {:noreply, socket}
  end

  def handle_event("search_suggestions", %{"q" => term}, socket) do
    {:noreply, socket |> assign(:suggestion_search, term) |> load_suggestions()}
  end

  def handle_event("search_elorus", _params, socket) do
    if elorus_ready?(socket) do
      %{transaction: transaction, month: month, current_scope: scope} = socket.assigns

      {:noreply,
       start_elorus_task(socket, :search, fn ->
         Invoicing.search_elorus(scope, transaction, month)
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("attach_elorus", %{"id" => id}, socket) do
    with true <- elorus_ready?(socket),
         %Elorus.Invoice{} = invoice <- socket.assigns.elorus_by_id[id] do
      %{transaction: transaction, current_scope: scope} = socket.assigns

      {:noreply,
       start_elorus_task(socket, :import, fn ->
         Invoicing.import_elorus_invoice(scope, invoice, transaction)
       end)}
    else
      _ -> {:noreply, socket}
    end
  end

  # The password is only in the closure of the task, which opens the API key (that
  # takes a while, as it is made to). It is never an assign, a flash or a result.
  def handle_event("unlock_elorus", %{"password" => password}, socket) when is_binary(password) do
    if socket.assigns.elorus_state == :locked and not socket.assigns.elorus_unlocking? do
      scope = socket.assigns.current_scope

      {:noreply,
       socket
       |> assign(:elorus_unlocking?, true)
       |> assign(:elorus_error, nil)
       |> start_async(:unlock_elorus, fn -> Elorus.Connection.unlock(scope, password) end)}
    else
      {:noreply, socket}
    end
  end

  # A run goes on when the page is left: what it proposes is stored, and shows the
  # next time the month is opened
  def handle_event(event, _, %{assigns: %{live_action: :transactions}} = socket)
      when event in ["run_month_close", "approve_proposal", "reject_proposal"],
      do: {:noreply, socket}

  def handle_event("run_month_close", _params, socket) do
    if socket.assigns.month_close_configured? and socket.assigns.month_close_task == nil do
      %{current_scope: scope, month: month} = socket.assigns

      task =
        Task.Supervisor.async_nolink(IkeEmails.TaskSupervisor, fn ->
          MonthClose.run(scope, month)
        end)

      {:noreply, assign(socket, :month_close_task, %{ref: task.ref, month: month})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("approve_proposal", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case MonthClose.get_proposal(scope, id) do
      # Approved or rejected already, in another tab or by a second click
      nil ->
        {:noreply, refresh(socket)}

      # The PDF is downloaded from Elorus, which takes a while
      %{kind: :import_elorus} = proposal ->
        {:noreply,
         start_async(socket, {:approve_proposal, proposal.id}, fn ->
           MonthClose.approve(scope, proposal)
         end)}

      proposal ->
        {:noreply, approved(socket, MonthClose.approve(scope, proposal))}
    end
  end

  def handle_event("reject_proposal", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    with %MonthClose.Proposal{} = proposal <- MonthClose.get_proposal(scope, id),
         do: MonthClose.reject(scope, proposal)

    {:noreply, refresh(socket)}
  end

  ## Reading the PDF with AI, see IkeEmailsWeb.InvoiceUpload

  @impl true
  def handle_async(:extract, result, socket),
    do: {:noreply, InvoiceUpload.extract_result(socket, socket.assigns.prefill, result)}

  def handle_async(:unlock_elorus, {:ok, :ok}, socket) do
    {:noreply,
     socket
     |> assign(:elorus_unlocking?, false)
     |> assign(:elorus_state, :unlocked)
     |> assign(:elorus_error, nil)}
  end

  def handle_async(:unlock_elorus, {:ok, {:error, reason}}, socket) do
    {:noreply, socket |> assign(:elorus_unlocking?, false) |> elorus_unavailable(reason)}
  end

  def handle_async(:unlock_elorus, {:exit, _reason}, socket) do
    # The reason is left out of the log: it can hold the arguments of the call, and
    # the password is one of them
    Logger.error("Unlocking Elorus crashed")
    {:noreply, socket |> assign(:elorus_unlocking?, false) |> elorus_unavailable(:crashed)}
  end

  def handle_async({:approve_proposal, _id}, {:ok, result}, socket) do
    {:noreply, approved(socket, result)}
  end

  def handle_async({:approve_proposal, _id}, {:exit, _reason}, socket) do
    # The reason is left out of the log: it can hold the arguments of the call, which
    # are the proposal and the transaction of the user. The crash report has it.
    Logger.error("Approving a proposal crashed")
    {:noreply, approved(socket, {:error, :crashed})}
  end

  defp approved(socket, :ok), do: refresh(socket)

  defp approved(socket, {:error, :has_invoices}),
    do: socket |> put_flash(:error, "That transaction has invoices.") |> refresh()

  # The proposal stays after an error
  defp approved(socket, {:error, reason}) do
    socket
    |> put_flash(:error, "The proposal was not applied. " <> approve_error_message(reason))
    |> refresh()
  end

  # The panel of a transaction that is money in is where Elorus is unlocked
  defp approve_error_message(:stale_proposal), do: "This proposal is no longer pending."

  defp approve_error_message(:locked),
    do: "Unlock Elorus first: open the panel of an income transaction and enter your password."

  defp approve_error_message(%Ecto.Changeset{}), do: "The values cannot be saved."
  defp approve_error_message(reason), do: elorus_error_message(reason)

  ## Elorus
  #
  # The calls to Elorus and the import of a PDF take a while, so they run in a
  # task of the task supervisor, and the LiveView goes on meanwhile. One at a time.

  # Whether the user has set Elorus up, and unlocked it with their password for a
  # while (see IkeEmails.Elorus.Connection): :not_configured, :locked or :unlocked
  defp elorus_state(scope) do
    cond do
      not Settings.elorus_configured?(scope) -> :not_configured
      Elorus.Connection.unlocked?(scope) -> :unlocked
      true -> :locked
    end
  end

  defp elorus_ready?(socket) do
    transaction = socket.assigns.transaction

    socket.assigns.elorus_state == :unlocked and socket.assigns.elorus_task == nil and
      transaction != nil and income?(transaction)
  end

  # The window of the unlocked credentials ended, or the settings changed, since the
  # state was asked: the panel follows
  defp follow_elorus_state(socket, reason) when reason in [:locked, :not_configured],
    do: assign(socket, :elorus_state, reason)

  defp follow_elorus_state(socket, _reason), do: socket

  defp elorus_unavailable(socket, reason) do
    socket |> follow_elorus_state(reason) |> assign(:elorus_error, elorus_error_message(reason))
  end

  defp income?(transaction), do: Decimal.positive?(transaction.amount)

  defp start_elorus_task(socket, action, fun) do
    task = Task.Supervisor.async_nolink(IkeEmails.TaskSupervisor, fun)

    socket
    |> assign(:elorus_task, %{
      ref: task.ref,
      action: action,
      transaction_id: socket.assigns.transaction.id
    })
    |> assign(:elorus_error, nil)
  end

  @impl true
  def handle_info({ref, result}, %{assigns: %{elorus_task: %{ref: ref} = task}} = socket) do
    Process.demonitor(ref, [:flush])
    {:noreply, socket |> assign(:elorus_task, nil) |> finish_elorus(task, result)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{assigns: %{elorus_task: %{ref: ref} = task}} = socket
      ) do
    Logger.error("The task for Elorus crashed: #{inspect(reason)}")
    {:noreply, socket |> assign(:elorus_task, nil) |> elorus_failed(task, :crashed)}
  end

  def handle_info({ref, result}, %{assigns: %{month_close_task: %{ref: ref} = task}} = socket) do
    Process.demonitor(ref, [:flush])

    {:noreply,
     socket |> assign(:month_close_task, nil) |> month_closed(task.month, result) |> refresh()}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{assigns: %{month_close_task: %{ref: ref} = task}} = socket
      ) do
    # The reason is left out of the log, as above: here the arguments are the
    # transactions of the user
    Logger.error("Proposing matches crashed")

    {:noreply,
     socket
     |> assign(:month_close_task, nil)
     |> month_closed(task.month, {:error, :crashed})
     |> refresh()}
  end

  # The result of a search whose panel was closed meanwhile
  def handle_info({:bank, event}, socket) do
    socket = BankSync.refresh(socket)
    {:noreply, if(event == :finished, do: refresh(socket), else: socket)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # The month is named, as the one that is open may not be the one of the run
  defp month_closed(socket, month, {:ok, %{proposed: count, elorus_skipped?: skipped?}}) do
    found =
      case count do
        0 -> "#{month_title(month)}: nothing could be matched with confidence."
        1 -> "#{month_title(month)}: 1 proposal to review."
        count -> "#{month_title(month)}: #{count} proposals to review."
      end

    skipped =
      if skipped?,
        do: " Elorus is locked, so the income was not searched there: unlock it and run again.",
        else: ""

    put_flash(socket, :info, found <> skipped)
  end

  defp month_closed(socket, month, {:error, reason}) do
    message = "Proposing matches for #{month_title(month)} stopped. "
    put_flash(socket, :error, message <> month_close_error_message(reason))
  end

  defp month_close_error_message(:too_many_steps),
    do: "It was not done: run it again for what is left. What it found is kept."

  defp month_close_error_message(:cut_off),
    do: "An answer of the AI was cut off. Run it again; what it found is kept."

  defp month_close_error_message(:already_running),
    do: "A run for this month is already going. Wait for it to end."

  defp month_close_error_message({:failed, _message}),
    do: "The AI call failed. Run it again; if it keeps failing, check AI_MODEL and the API key."

  defp month_close_error_message(:invalid_response),
    do: "The AI answered with something unexpected. Try again."

  defp month_close_error_message(reason)
       when reason in [:not_configured, :missing_key, :unauthorized, :rate_limited, :timeout],
       do: InvoiceUpload.extraction_error_message(reason)

  defp month_close_error_message(_reason), do: "Something went wrong. Try again."

  defp finish_elorus(socket, %{action: :search}, {:ok, invoices}) do
    stored =
      Invoicing.imported_elorus_ids(socket.assigns.current_scope, Enum.map(invoices, & &1.id))

    socket
    |> assign(:elorus_loaded?, true)
    |> assign(:elorus_by_id, Map.new(invoices, &{&1.id, &1}))
    |> assign(:elorus_stored, stored)
    |> stream(:elorus_invoices, invoices, reset: true)
  end

  defp finish_elorus(socket, %{action: :import} = task, {:ok, _invoice}) do
    socket = put_flash(socket, :info, "Invoice attached from Elorus.")

    # The panel of the transaction is closed. Another one may be open by now, so
    # only the rows of the month are brought up to date.
    if open_panel?(socket, task),
      do: push_patch(socket, to: list_path(socket.assigns.live_action, socket.assigns.month)),
      else: refresh(socket)
  end

  defp finish_elorus(socket, task, {:error, reason}), do: elorus_failed(socket, task, reason)
  defp finish_elorus(socket, task, other), do: elorus_failed(socket, task, {:unexpected, other})

  defp elorus_failed(socket, task, reason) do
    message = elorus_error_message(reason)
    socket = follow_elorus_state(socket, reason)

    if open_panel?(socket, task),
      do: assign(socket, :elorus_error, message),
      else: put_flash(socket, :error, "The invoice from Elorus was not attached. " <> message)
  end

  # Whether the panel of the transaction the task is for is the one that is open
  defp open_panel?(socket, task),
    do: match?(%{id: id} when id == task.transaction_id, socket.assigns.transaction)

  defp elorus_error_message(reason) when reason in [:unauthorized, :forbidden],
    do: "Elorus refused the API key."

  defp elorus_error_message({:rate_limited, seconds}) when is_integer(seconds),
    do: "Elorus is limiting requests. Try again in #{seconds} seconds."

  defp elorus_error_message({:rate_limited, nil}),
    do: "Elorus is limiting requests. Try again in a minute."

  defp elorus_error_message(:business_not_configured),
    do: "Set the name of your business in Settings to import invoices from Elorus."

  defp elorus_error_message(:locked), do: "Enter your password to use Elorus again."

  defp elorus_error_message(:not_configured),
    do: "Add your Elorus API key and organization in Settings to use Elorus."

  defp elorus_error_message(:invalid_credentials),
    do: "The Elorus API key or organization in Settings cannot be used. Set them again there."

  defp elorus_error_message(:invalid_password), do: "That password is not right."

  defp elorus_error_message(:undecryptable),
    do: "Your saved Elorus key cannot be unlocked, set it again in Settings."

  defp elorus_error_message(:not_found), do: "Elorus does not have that invoice any more."

  defp elorus_error_message(:too_large),
    do:
      "The PDF from Elorus is larger than #{div(IkeEmails.Storage.max_pdf_bytes(), 1_000_000)} MB."

  defp elorus_error_message(:not_a_pdf), do: "Elorus did not return a PDF for that invoice."

  defp elorus_error_message(:invalid_response),
    do: "Elorus answered with something unexpected. Try again later."

  defp elorus_error_message(:too_many_pages),
    do: "Elorus has too many invoices for this month to list."

  defp elorus_error_message(:unknown_transaction),
    do: "The transaction does not exist any more."

  defp elorus_error_message(:invalid_elorus_invoice),
    do: "That invoice has no total or date in Elorus."

  defp elorus_error_message(%Ecto.Changeset{} = changeset) do
    problems =
      changeset
      |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
      |> Enum.map_join(", ", fn {field, messages} ->
        "#{field |> to_string() |> String.replace("_", " ")} #{Enum.join(List.wrap(messages), ", ")}"
      end)

    "The invoice from Elorus cannot be stored: #{problems}."
  end

  defp elorus_error_message({:storage, _reason} = reason) do
    Logger.error("Storing an invoice PDF from Elorus failed: #{inspect(reason)}")
    "The PDF could not be stored. Try again."
  end

  defp elorus_error_message({:unexpected_status, status, _body} = reason) do
    Logger.warning("Elorus failed: #{inspect(reason)}")
    "Elorus answered with an unexpected status (#{status}). Try again later."
  end

  # The request itself failed: a timeout, a refused connection...
  defp elorus_error_message(%{__exception__: true} = exception) do
    Logger.warning("Elorus failed: #{Exception.message(exception)}")
    "Could not reach Elorus. Try again."
  end

  defp elorus_error_message(reason) do
    Logger.warning("Elorus failed: #{inspect(reason)}")
    "Something went wrong with Elorus. Try again."
  end

  ## Rendering

  defp list_path(:transactions, _month), do: ~p"/transactions"
  defp list_path(_, month), do: month_path(month)
  defp month_param(month), do: Calendar.strftime(month, "%Y-%m")
  defp month_path(month), do: ~p"/?month=#{month_param(month)}"
  defp month_title(month), do: Calendar.strftime(month, "%B %Y")
  defp format_date(date), do: Calendar.strftime(date, "%d/%m/%Y")

  defp transaction_money(transaction),
    do: transaction.amount |> Money.cents_from_decimal() |> Money.format()

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :history?, assigns.live_action == :transactions)

    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      active={if(@history?, do: :transactions, else: :reconciliation)}
    >
      <.header>
        {@page_title}
        <:subtitle>
          {if @history?,
            do: "Browse bank activity and match invoices across all months.",
            else: "Match every payment of the month to its invoice."}
        </:subtitle>
        <:actions>
          <BankSync.button_control configured={@bank_configured} status={@bank_status} />
          <%= if @history? do %>
            <TransactionHistory.export
              form={@filter_form}
              disabled={@totals.count == 0 or @filter_error != nil}
            />
          <% else %>
            <.button
              :if={@month_close_configured? and @summary.missing + @summary.income > 0}
              id="run-month-close"
              phx-click="run_month_close"
              disabled={@month_close_task != nil}
              title="Let AI look for the invoice of every open transaction. Nothing changes until you approve."
            >
              <.icon
                name={if(@month_close_task, do: "hero-arrow-path", else: "hero-sparkles")}
                class={if(@month_close_task, do: "size-4 animate-spin", else: "size-4")}
              />
              {if(@month_close_task, do: "Looking for matches…", else: "Propose matches")}
            </.button>
            <%= if @statement do %>
              <.button id="download-month-report" href={~p"/reports/#{month_param(@month)}"}>
                <.icon name="hero-arrow-down-tray" class="size-4" /> Month report
              </.button>
            <% else %>
              <.button
                id="download-month-report"
                disabled
                title="Upload the statement of this month first"
              >
                <.icon name="hero-arrow-down-tray" class="size-4" /> Month report
              </.button>
            <% end %>
          <% end %>
        </:actions>
      </.header>

      <BankSync.panel
        attempt={@sync_attempt}
        status={@bank_status}
        dialog={@bank_dialog}
        error={@bank_error}
        form={@bank_form}
      />

      <%= if @history? do %>
        <TransactionHistory.toolbar form={@filter_form} error={@filter_error} totals={@totals} />
      <% else %>
        <div id="month-nav" class="flex items-center justify-between gap-3">
          <.link
            patch={month_path(Date.shift(@month, month: -1))}
            id="prev-month"
            aria-label="Previous month"
            class="rounded-lg p-2 text-base-content/60 transition-colors hover:bg-base-200 hover:text-base-content"
          >
            <.icon name="hero-chevron-left" class="size-5" />
          </.link>
          <div class="flex flex-col items-center">
            <h2 id="month-title" class="text-xl font-semibold tracking-tight">
              {month_title(@month)}
            </h2>
            <.form
              for={to_form(%{"month" => month_param(@month)}, as: :jump)}
              id="month-form"
              phx-change="jump"
              class="mt-1"
            >
              <select
                name="month"
                id="month-select"
                class="select select-ghost select-xs text-base-content/60"
                aria-label="Jump to month"
              >
                <option :if={@month not in @months} value={month_param(@month)} selected>
                  {month_title(@month)}
                </option>
                <option
                  :for={month <- @months}
                  value={month_param(month)}
                  selected={month == @month}
                >
                  {month_title(month)}
                </option>
              </select>
            </.form>
          </div>
          <.link
            patch={month_path(Date.shift(@month, month: 1))}
            id="next-month"
            aria-label="Next month"
            class="rounded-lg p-2 text-base-content/60 transition-colors hover:bg-base-200 hover:text-base-content"
          >
            <.icon name="hero-chevron-right" class="size-5" />
          </.link>
        </div>

        <.summary summary={@summary} />
      <% end %>

      <div
        id="transactions"
        phx-update="stream"
        class="divide-y divide-base-300 overflow-hidden rounded-2xl bg-base-100 ring-1 ring-base-300"
      >
        <div
          id="transactions-empty"
          class="hidden px-6 py-12 text-center text-base-content/60 only:block"
        >
          <%= cond do %>
            <% !@history? -> %>
              No transactions in {month_title(@month)}.
            <% @filtered? -> %>
              No transactions match your filters.
            <% true -> %>
              No transactions yet. Sync your bank to import your history.
          <% end %>
        </div>
        <.transaction_row
          :for={{id, transaction} <- @streams.transactions}
          id={id}
          transaction={transaction}
          month={@month}
          history?={@history?}
        />
      </div>
      <%= if @history? do %>
        <TransactionHistory.pagination page={@filters.page} pages={@pages} />
      <% end %>

      <.panel
        :if={@transaction}
        id="attach-panel"
        close_path={list_path(@live_action, @month)}
        class="max-w-4xl"
      >
        <:title>Add an invoice</:title>
        <:subtitle>
          <span id="attach-transaction">
            {format_date(@transaction.date)} · {@transaction.description} ·
            <span class="font-medium tabular-nums">{transaction_money(@transaction)}</span>
          </span>
        </:subtitle>

        <div
          :if={@duplicate}
          id="duplicate-notice"
          class="mb-6 flex items-center justify-between gap-4 rounded-xl bg-amber-500/10 p-4 text-sm ring-1 ring-amber-500/30"
        >
          <p>
            This PDF is already stored as the invoice of <strong>{@duplicate.issuer_name}</strong>
            ({format_date(@duplicate.date)}, <.invoice_amount invoice={@duplicate} />).
          </p>
          <.button id="attach-duplicate" phx-click="attach_existing" phx-value-id={@duplicate.id}>
            Attach it
          </.button>
        </div>

        <div class="grid gap-8 md:grid-cols-2">
          <section>
            <h3 class="mb-3 text-sm font-semibold uppercase tracking-wide text-base-content/60">
              Upload a new invoice
            </h3>
            <.invoice_form
              form={@form}
              upload={@uploads.pdf}
              pdf_error={@pdf_error}
              extract_configured?={@extract_configured?}
              extracting?={@extracting?}
              extract_error={@extract_error}
              submit_label="Save invoice"
            />
          </section>

          <div class="space-y-8">
            <section>
              <h3 class="mb-3 text-sm font-semibold uppercase tracking-wide text-base-content/60">
                Attach an existing invoice
              </h3>
              <.form
                for={to_form(%{"q" => @suggestion_search}, as: :suggestions)}
                id="suggestion-search"
                phx-change="search_suggestions"
              >
                <.input
                  name="q"
                  value={@suggestion_search}
                  type="search"
                  placeholder="Search by issuer, receiver or number"
                  phx-debounce="250"
                />
              </.form>
              <div id="suggestions" phx-update="stream" class="space-y-2">
                <p id="suggestions-empty" class="hidden text-sm text-base-content/60 only:block">
                  No invoices to attach.
                </p>
                <.suggestion
                  :for={{id, invoice} <- @streams.suggestions}
                  id={id}
                  invoice={invoice}
                  transaction={@transaction}
                />
              </div>
            </section>

            <section :if={income?(@transaction)} id="elorus-section">
              <h3 class="mb-3 text-sm font-semibold uppercase tracking-wide text-base-content/60">
                Invoices in Elorus
              </h3>
              <.button
                :if={@elorus_state == :unlocked}
                id="search-elorus"
                type="button"
                class="btn btn-sm"
                phx-click="search_elorus"
                disabled={@elorus_task != nil}
              >
                <.icon name="hero-magnifying-glass" class="size-4" />
                {if @elorus_task && @elorus_task.action == :search,
                  do: "Searching...",
                  else: "Search #{month_title(@month)}"}
              </.button>
              <p
                :if={@elorus_state == :not_configured}
                id="elorus-unconfigured"
                class="text-sm text-base-content/60"
              >
                Add your Elorus API key and organization in
                <.link navigate={~p"/settings"} class="font-medium text-primary hover:underline">
                  Settings
                </.link>
                to look up invoices in Elorus.
              </p>
              <%!-- No field=, so that what is typed is never sent back to the page, and its
                    name is top level, which is how the logs know to leave it out --%>
              <.form
                :if={@elorus_state == :locked}
                for={to_form(%{})}
                id="elorus-unlock-form"
                phx-submit="unlock_elorus"
                class="flex flex-wrap items-end gap-2"
              >
                <div class="min-w-48 flex-1">
                  <.input
                    type="password"
                    name="password"
                    id="elorus-unlock-password"
                    label="Your password, to use Elorus"
                    value=""
                    autocomplete="current-password"
                    required
                  />
                </div>
                <.button
                  id="unlock-elorus"
                  type="submit"
                  class="btn btn-sm btn-primary mb-2"
                  disabled={@elorus_unlocking?}
                  phx-disable-with="Unlocking..."
                >
                  <.icon name="hero-lock-open" class="size-4" /> Unlock
                </.button>
              </.form>
              <p
                :if={@elorus_error}
                id="elorus-error"
                role="alert"
                class="mt-3 rounded-lg bg-error/10 px-3 py-2 text-sm text-error"
              >
                {@elorus_error}
              </p>
              <p
                :if={@elorus_task && @elorus_task.action == :import}
                id="elorus-importing"
                class="mt-3 text-sm text-base-content/60"
              >
                Attaching the invoice from Elorus...
              </p>
              <%!-- The rows of a stream are not drawn again when a task starts or ends, so the
                    container says that one runs, and the buttons follow it with CSS --%>
              <div
                :if={@elorus_loaded?}
                id="elorus-invoices"
                phx-update="stream"
                data-busy={@elorus_task != nil}
                class="group mt-3 space-y-2"
              >
                <p id="elorus-empty" class="hidden text-sm text-base-content/60 only:block">
                  No invoices in Elorus for {month_title(@month)}.
                </p>
                <.elorus_invoice
                  :for={{id, invoice} <- @streams.elorus_invoices}
                  id={id}
                  invoice={invoice}
                  transaction={@transaction}
                  stored={MapSet.member?(@elorus_stored, invoice.id)}
                />
              </div>
            </section>
          </div>
        </div>
      </.panel>
    </Layouts.app>
    """
  end

  attr :summary, :map, required: true

  defp summary(assigns) do
    summary = assigns.summary
    reconciled = summary.paid_reconciled
    payments = reconciled + summary.missing
    assigns = assign(assigns, reconciled: reconciled, payments: payments)

    ~H"""
    <div id="month-summary" class="grid grid-cols-2 gap-3 sm:grid-cols-4">
      <.stat id="stat-invoiced" label="Invoiced" value={@summary.invoiced} />
      <.stat id="stat-exempt" label="No invoice needed" value={@summary.exempt} />
      <.stat
        id="stat-missing"
        label="Missing"
        value={@summary.missing}
        tone={if(@summary.missing > 0, do: :warn)}
      >
        <span :if={@summary.missing > 0} class="tabular-nums">
          {Money.format(@summary.missing_cents)}
        </span>
      </.stat>
      <.stat id="stat-income" label="Income" value={@summary.income} />
      <div :if={@payments > 0} class="col-span-2 sm:col-span-4">
        <div class="mb-1 flex justify-between text-xs text-base-content/60">
          <span id="reconciled-count">{@reconciled} of {@payments} payments reconciled</span>
          <span :if={@summary.missing == 0} class="font-medium text-emerald-600 dark:text-emerald-400">
            All done
          </span>
        </div>
        <progress
          id="reconciled-progress"
          class="progress progress-success h-1.5 w-full"
          value={@reconciled}
          max={@payments}
        />
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :integer, required: true
  attr :tone, :atom, default: nil
  slot :inner_block

  defp stat(assigns) do
    ~H"""
    <div
      id={@id}
      class={[
        "rounded-xl p-4 ring-1 ring-inset",
        if(@tone == :warn,
          do: "bg-amber-500/10 ring-amber-500/30",
          else: "bg-base-100 ring-base-300"
        )
      ]}
    >
      <div class="text-xs font-medium uppercase tracking-wide text-base-content/60">{@label}</div>
      <div class="mt-1 flex items-baseline gap-2">
        <span class="text-2xl font-semibold tabular-nums">{@value}</span>
        <span class="text-sm text-base-content/70">{render_slot(@inner_block)}</span>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :transaction, :map, required: true
  attr :month, :any, required: true

  attr :history?, :boolean, required: true

  defp transaction_row(assigns) do
    transaction = assigns.transaction
    status = Banking.status(transaction)
    debit? = Decimal.negative?(transaction.amount)
    assigns = assign(assigns, status: status, debit?: debit?)

    ~H"""
    <%= if @history? do %>
      <TransactionHistory.row id={@id} transaction={@transaction} status={@status}>
        <.transaction_actions
          id={@id}
          transaction={@transaction}
          status={@status}
          history?={true}
          month={@month}
        />
      </TransactionHistory.row>
    <% else %>
      <div id={@id} data-status={@status} class="px-4 py-4 sm:px-6">
        <div class="flex flex-wrap items-start gap-x-4 gap-y-2">
          <div class="w-20 shrink-0 pt-0.5 text-sm tabular-nums text-base-content/60">
            {Calendar.strftime(@transaction.date, "%d/%m")}
          </div>
          <div class="min-w-0 flex-1 basis-56">
            <div class="font-medium">{@transaction.description}</div>
            <div
              :if={@transaction.sender_details || @transaction.additional_information}
              class="truncate text-sm text-base-content/60"
            >
              {Enum.join(
                Enum.reject(
                  [@transaction.sender_details, @transaction.additional_information],
                  &is_nil/1
                ),
                " · "
              )}
            </div>
          </div>
          <div class="text-right">
            <div class={[
              "font-semibold tabular-nums",
              !@debit? && "text-emerald-600 dark:text-emerald-400"
            ]}>
              {transaction_money(@transaction)}
            </div>
            <div
              :if={@transaction.conversion_details}
              class="text-xs tabular-nums text-base-content/60"
            >
              {@transaction.conversion_details}
            </div>
          </div>
          <div class="w-40 text-right">
            <.status_badge status={@status} id={"status-#{@transaction.id}"} />
          </div>
        </div>

        <.transaction_actions
          id={@id}
          transaction={@transaction}
          status={@status}
          history?={false}
          month={@month}
        />
      </div>
    <% end %>
    """
  end

  attr :id, :string, required: true
  attr :transaction, :map, required: true
  attr :status, :atom, required: true
  attr :history?, :boolean, required: true
  attr :month, :any, required: true

  defp transaction_actions(assigns) do
    ~H"""
    <div class={["space-y-2", !@history? && "mt-3 sm:pl-24"]}>
      <div
        :for={invoice <- @transaction.invoices}
        id={"#{@id}-invoice-#{invoice.id}"}
        class="flex flex-wrap items-center gap-x-3 gap-y-1 rounded-lg bg-base-200/60 px-3 py-2 text-sm"
      >
        <.icon name="hero-document-text" class="size-4 shrink-0 text-primary" />
        <span class="font-medium">{invoice.issuer_name}</span>
        <span :if={invoice.receiver_name} class="text-base-content/60">
          → {invoice.receiver_name}
        </span>
        <span :if={invoice.number} class="text-base-content/60">#{invoice.number}</span>
        <span class="text-base-content/60">{format_date(invoice.date)}</span>
        <.invoice_amount invoice={invoice} />
        <span class="flex-1" />
        <a
          href={~p"/invoices/#{invoice.id}/pdf"}
          target="_blank"
          rel="noopener"
          class="font-medium text-primary hover:underline"
        >
          PDF
        </a>
        <button
          type="button"
          id={"detach-#{@transaction.id}-#{invoice.id}"}
          phx-click="detach"
          phx-value-invoice-id={invoice.id}
          phx-value-transaction-id={@transaction.id}
          aria-label="Detach invoice"
          class="text-base-content/50 transition-colors hover:text-error"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>

      <div
        :if={@transaction.no_invoice}
        id={"#{@id}-note"}
        class="flex items-center gap-3 rounded-lg bg-base-200/60 px-3 py-2 text-sm"
      >
        <.icon name="hero-chat-bubble-left-ellipsis" class="size-4 shrink-0 text-base-content/50" />
        <span class="min-w-0 flex-1 break-words">
          <span class="font-medium">No invoice needed</span>
          <span :if={@transaction.no_invoice_note} class="text-base-content/70">
            &middot; {@transaction.no_invoice_note}
          </span>
        </span>
        <button
          type="button"
          id={"clear-no-invoice-#{@transaction.id}"}
          phx-click="clear_no_invoice"
          phx-value-id={@transaction.id}
          class="font-medium text-primary hover:underline"
        >
          Clear
        </button>
      </div>

      <.proposal
        :if={!@history? && @transaction.proposal && @status in [:missing, :income]}
        proposal={@transaction.proposal}
        transaction={@transaction}
      />

      <div class="flex flex-wrap items-center gap-2">
        <.link
          patch={
            if(@history?,
              do: ~p"/transactions?attach=#{@transaction.id}",
              else: ~p"/transactions/#{@transaction.id}/invoice?month=#{month_param(@month)}"
            )
          }
          id={"add-invoice-#{@transaction.id}"}
          class="inline-flex items-center gap-1 rounded-lg px-2.5 py-1 text-sm font-medium text-primary transition-colors hover:bg-primary/10"
        >
          <.icon name="hero-plus-small" class="size-4" /> Add invoice
        </.link>
        <button
          :if={@status in [:missing, :income]}
          type="button"
          id={"toggle-no-invoice-#{@transaction.id}"}
          phx-click={JS.toggle(to: "#no-invoice-form-#{@transaction.id}", display: "flex")}
          class="inline-flex items-center gap-1 rounded-lg px-2.5 py-1 text-sm font-medium text-base-content/60 transition-colors hover:bg-base-200 hover:text-base-content"
        >
          <.icon name="hero-minus-circle" class="size-4" /> No invoice needed
        </button>
        <.link
          :if={@history?}
          id={"reconcile-#{@transaction.id}"}
          navigate={month_path(@transaction.date)}
          class="inline-flex items-center gap-1 rounded-lg px-2.5 py-1 text-sm font-medium text-base-content/70 transition-colors hover:bg-base-200"
        >
          <.icon name="hero-calendar-days" class="size-4" />
          Reconcile {month_title(@transaction.date)}
        </.link>
      </div>
      <.no_invoice_form :if={@status in [:missing, :income]} transaction={@transaction} />
    </div>
    """
  end

  attr :proposal, :map, required: true
  attr :transaction, :map, required: true

  # What the month-close agent proposes for the transaction, to approve or reject
  defp proposal(assigns) do
    assigns =
      assign(
        assigns,
        :elorus,
        assigns.proposal.kind == :import_elorus &&
          Elorus.Invoice.from_api(assigns.proposal.elorus_invoice)
      )

    ~H"""
    <div
      id={"proposal-#{@transaction.id}"}
      data-kind={@proposal.kind}
      class="flex flex-wrap items-center gap-x-3 gap-y-2 rounded-lg border border-dashed border-primary/40 bg-primary/5 px-3 py-2 text-sm"
    >
      <.icon name="hero-sparkles" class="size-4 shrink-0 text-primary" />
      <div class="min-w-0 flex-1 basis-64">
        <div class="flex flex-wrap items-center gap-x-2">
          <span
            :if={@proposal.connection}
            class="text-xs font-medium text-primary"
            id={"source-#{@proposal.id}"}
          >
            Proposed by {@proposal.connection.name}
          </span>
          <%= case @proposal.kind do %>
            <% :attach -> %>
              <span class="font-medium">Attach {@proposal.invoice.issuer_name}</span>
              <span :if={@proposal.invoice.number} class="text-base-content/60">
                #{@proposal.invoice.number}
              </span>
              <span class="text-base-content/60">{format_date(@proposal.invoice.date)}</span>
              <.invoice_amount invoice={@proposal.invoice} />
              <a
                href={~p"/invoices/#{@proposal.invoice.id}/pdf"}
                target="_blank"
                rel="noopener"
                class="font-medium text-primary hover:underline"
              >
                PDF
              </a>
            <% :import_elorus -> %>
              <span class="font-medium">
                Import {@elorus.representation || "an invoice"} from Elorus
              </span>
              <span :if={@elorus.client_name} class="text-base-content/60">
                {@elorus.client_name}
              </span>
              <span :if={@elorus.date} class="text-base-content/60">
                {format_date(@elorus.date)}
              </span>
              <span :if={@elorus.total} class="tabular-nums">
                {Money.format(Money.cents_from_decimal(@elorus.total), @elorus.currency_code || "EUR")}
              </span>
            <% :no_invoice -> %>
              <span class="font-medium">No invoice needed</span>
              <span :if={@proposal.note} class="text-base-content/70">
                &middot; {@proposal.note}
              </span>
          <% end %>
        </div>
        <div class="break-words text-base-content/60">{@proposal.rationale}</div>
      </div>
      <button
        type="button"
        id={"approve-proposal-#{@proposal.id}"}
        phx-click="approve_proposal"
        phx-value-id={@proposal.id}
        phx-disable-with="Applying…"
        class="rounded-lg bg-primary px-2.5 py-1 font-medium text-primary-content transition hover:brightness-110 active:scale-95"
      >
        Approve
      </button>
      <button
        type="button"
        id={"reject-proposal-#{@proposal.id}"}
        phx-click="reject_proposal"
        phx-value-id={@proposal.id}
        class="rounded-lg px-2.5 py-1 font-medium text-base-content/60 transition-colors hover:bg-base-200 hover:text-base-content"
      >
        Reject
      </button>
    </div>
    """
  end

  attr :transaction, :map, required: true

  defp no_invoice_form(assigns) do
    assigns =
      assign(
        assigns,
        :form,
        to_form(%{"id" => assigns.transaction.id, "note" => ""}, as: :exempt)
      )

    ~H"""
    <.form
      for={@form}
      id={"no-invoice-form-#{@transaction.id}"}
      phx-submit="mark_no_invoice"
      class="hidden items-start gap-2"
    >
      <input type="hidden" name="exempt[id]" value={@transaction.id} />
      <div class="flex-1">
        <.input
          field={@form[:note]}
          id={"exempt-note-#{@transaction.id}"}
          type="text"
          placeholder="Reason (optional), e.g. tax payment, dividend, bank fee"
        />
      </div>
      <.button type="submit" class="btn btn-sm btn-primary mt-0.5" phx-disable-with="...">
        Save
      </.button>
    </.form>
    """
  end

  attr :id, :string, required: true
  attr :invoice, :map, required: true
  attr :transaction, :map, required: true
  attr :stored, :boolean, required: true

  defp elorus_invoice(assigns) do
    assigns =
      assign(assigns, match?: Invoicing.elorus_match?(assigns.invoice, assigns.transaction))

    ~H"""
    <div id={@id} class="flex items-center gap-3 rounded-lg bg-base-200/60 px-3 py-2 text-sm">
      <div class="min-w-0 flex-1">
        <div class="flex flex-wrap items-center gap-x-2">
          <span class="font-medium">{@invoice.client_name}</span>
          <span
            :if={@match?}
            class="rounded-full bg-emerald-500/10 px-2 text-xs font-medium text-emerald-700 dark:text-emerald-300"
          >
            same amount
          </span>
          <span
            :if={@stored}
            class="rounded-full bg-sky-500/10 px-2 text-xs font-medium text-sky-700 dark:text-sky-300"
          >
            stored
          </span>
        </div>
        <div class="text-base-content/60">
          <span :if={@invoice.date}>{"#{format_date(@invoice.date)} · "}</span>
          <span class="tabular-nums">{elorus_total(@invoice)}</span>
          <span :if={@invoice.representation}>{" · #{@invoice.representation}"}</span>
          <span :if={@invoice.status}>{" · #{@invoice.status}"}</span>
        </div>
      </div>
      <a
        :if={@invoice.permalink}
        href={@invoice.permalink}
        target="_blank"
        rel="noopener noreferrer"
        class="text-primary hover:underline"
      >
        Elorus
      </a>
      <.button
        id={"attach-elorus-#{@invoice.id}"}
        class="btn btn-sm btn-primary btn-soft group-data-[busy]:pointer-events-none group-data-[busy]:opacity-50"
        phx-click="attach_elorus"
        phx-value-id={@invoice.id}
      >
        Attach
      </.button>
    </div>
    """
  end

  defp elorus_total(%{total: %Decimal{} = total, currency_code: currency}),
    do: total |> Money.cents_from_decimal() |> Money.format(currency)

  defp elorus_total(_invoice), do: "-"

  attr :id, :string, required: true
  attr :invoice, :map, required: true
  attr :transaction, :map, required: true

  defp suggestion(assigns) do
    exact? = Invoicing.same_amount?(assigns.invoice, assigns.transaction)
    assigns = assign(assigns, exact?: exact?, matched: length(assigns.invoice.transactions))

    ~H"""
    <div id={@id} class="flex items-center gap-3 rounded-lg bg-base-200/60 px-3 py-2 text-sm">
      <div class="min-w-0 flex-1">
        <div class="flex flex-wrap items-center gap-x-2">
          <span class="font-medium">{@invoice.issuer_name}</span>
          <span :if={@invoice.receiver_name} class="text-base-content/60">
            → {@invoice.receiver_name}
          </span>
          <span
            :if={@exact?}
            class="rounded-full bg-emerald-500/10 px-2 text-xs font-medium text-emerald-700 dark:text-emerald-300"
          >
            same amount
          </span>
          <span
            :if={@matched == 0}
            class="rounded-full bg-sky-500/10 px-2 text-xs font-medium text-sky-700 dark:text-sky-300"
          >
            unmatched
          </span>
        </div>
        <div class="text-base-content/60">
          {format_date(@invoice.date)} · <.invoice_amount invoice={@invoice} />
          <span :if={@invoice.number}> · #{@invoice.number}</span>
        </div>
      </div>
      <a
        href={~p"/invoices/#{@invoice.id}/pdf"}
        target="_blank"
        rel="noopener"
        class="text-primary hover:underline"
      >
        PDF
      </a>
      <.button
        id={"attach-existing-#{@invoice.id}"}
        class="btn btn-sm btn-primary btn-soft"
        phx-click="attach_existing"
        phx-value-id={@invoice.id}
      >
        Attach
      </.button>
    </div>
    """
  end
end
