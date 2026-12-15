defmodule IkeEmailsWeb.TransactionHistory do
  @moduledoc "The all-months view of reconciliation, with filters kept in the LiveView."

  use IkeEmailsWeb, :html
  import Phoenix.LiveView, only: [stream: 4]
  import IkeEmailsWeb.InvoiceComponents, only: [status_badge: 1]

  alias IkeEmails.Banking
  alias IkeEmails.Banking.TransactionFilter
  alias IkeEmails.Money

  @defaults %{"direction" => "all", "status" => "all", "sort" => "newest"}

  def init(socket) do
    socket
    |> assign_new(:filters, fn -> %TransactionFilter{} end)
    |> assign_new(:filter_form, fn -> to_form(@defaults, as: :filters) end)
    |> assign_new(:filter_error, fn -> nil end)
    |> refresh()
  end

  def filter(socket, params) do
    socket = assign(socket, :filter_form, to_form(Map.merge(@defaults, params), as: :filters))

    case TransactionFilter.parse(params) do
      {:ok, filters} ->
        socket |> assign(filters: filters, filter_error: nil) |> refresh()

      {:error, reason} ->
        assign(socket, :filter_error, reason)
    end
  end

  def page(socket, page) do
    case Integer.parse(page) do
      {number, ""} ->
        socket
        |> assign(:filters, %{socket.assigns.filters | page: number})
        |> refresh()
        |> Phoenix.LiveView.push_event("transaction-page", %{})

      _ ->
        socket
    end
  end

  def refresh(socket) do
    filters = socket.assigns.filters
    result = Banking.paginate_transactions(socket.assigns.current_scope, filters)
    filtered? = %{filters | page: 1, sort: "newest"} != %TransactionFilter{}

    socket
    |> assign(
      filters: %{filters | page: result.page},
      pages: result.pages,
      totals: result.totals,
      filtered?: filtered?
    )
    |> stream(:transactions, result.transactions, reset: true)
  end

  attr :form, :any, required: true
  attr :disabled, :boolean, required: true

  def export(assigns) do
    ~H"""
    <.form for={@form} id="export-transactions" action={~p"/transactions/export"} method="post">
      <input
        :for={key <- [:search, :from, :to, :direction, :status, :min, :max, :sort]}
        type="hidden"
        name={@form[key].name}
        value={@form[key].value || ""}
      />
      <button
        id="export-csv"
        title="Download original bank data for all matching transactions. Import text fields as text in spreadsheets."
        type="submit"
        disabled={@disabled}
        class="inline-flex items-center gap-2 rounded-lg border border-base-300 bg-base-100 px-3 py-2 text-sm font-medium shadow-sm transition hover:bg-base-200 disabled:cursor-not-allowed disabled:opacity-50"
      >
        <.icon name="hero-arrow-down-tray" class="size-4" /> Export CSV
      </button>
    </.form>
    """
  end

  attr :form, :any, required: true
  attr :error, :string, required: true
  attr :totals, :map, required: true

  def toolbar(assigns) do
    ~H"""
    <section aria-label="Transaction filters" class="space-y-4">
      <.form
        for={@form}
        id="transaction-filters"
        phx-change="filter_transactions"
        phx-submit="filter_transactions"
        class="grid grid-cols-2 items-start gap-x-3 rounded-2xl bg-base-100 px-4 py-3 ring-1 ring-base-300 sm:grid-cols-4 lg:grid-cols-6"
      >
        <div class="col-span-2 min-w-0 lg:col-span-4">
          <.input
            field={@form[:search]}
            type="search"
            label="Search transactions"
            placeholder="Description, reference, sender or details"
            autocomplete="off"
            phx-debounce="250"
            maxlength="256"
            class={control_class()}
          />
        </div>
        <button
          id="toggle-filters"
          type="button"
          aria-controls="more-filters"
          aria-expanded="false"
          phx-click={
            JS.toggle_class("max-sm:hidden", to: "#more-filters")
            |> JS.toggle_attribute({"aria-expanded", "true", "false"})
          }
          class="inline-flex h-10 items-center justify-center gap-1.5 rounded-lg text-sm font-medium hover:bg-base-200 aria-expanded:bg-base-200 sm:hidden"
        >
          <.icon name="hero-adjustments-horizontal" class="size-4" /> Filters &amp; sort
        </button>
        <div id="more-filters" class="contents max-sm:hidden">
          <.input field={@form[:from]} type="date" label="From" class={control_class()} />
          <.input field={@form[:to]} type="date" label="To" class={control_class()} />
          <.select
            field={@form[:direction]}
            label="Direction"
            options={[{"All directions", "all"}, {"Money in", "in"}, {"Money out", "out"}]}
          />
          <.select
            field={@form[:status]}
            label="Status"
            options={[
              {"All statuses", "all"},
              {"Invoiced", "invoiced"},
              {"Missing invoice", "missing"},
              {"No invoice needed", "exempt"},
              {"Income", "income"}
            ]}
          />
          <.input
            field={@form[:min]}
            label="Min amount (€)"
            placeholder="0,00"
            phx-debounce="250"
            maxlength="40"
            class={control_class()}
          />
          <.input
            field={@form[:max]}
            label="Max amount (€)"
            placeholder="Any"
            phx-debounce="250"
            maxlength="40"
            class={control_class()}
          />
          <.select
            field={@form[:sort]}
            label="Sort by"
            options={[
              {"Newest first", "newest"},
              {"Oldest first", "oldest"},
              {"Highest amount", "highest"},
              {"Lowest amount", "lowest"}
            ]}
          />
        </div>
        <button
          id="clear-filters"
          type="button"
          phx-click="clear_filters"
          class="sm:mb-3 max-sm:col-start-2 max-sm:row-start-2 inline-flex h-10 items-center justify-center gap-1 self-end rounded-lg text-sm font-medium text-primary transition-colors hover:bg-primary/10"
        >
          <.icon name="hero-x-mark" class="size-4" /> Clear filters
        </button>
        <p :if={@error} role="alert" id="filter-error" class="col-span-full pb-1 text-sm text-error">
          {@error} Showing the last valid results.
        </p>
      </.form>
      <dl id="transaction-totals" class="grid grid-cols-2 gap-3 sm:grid-cols-3">
        <.total id="money-in" label="Money in" value={@totals.incoming} icon="hero-arrow-down-left" />
        <.total id="money-out" label="Money out" value={@totals.outgoing} icon="hero-arrow-up-right" />
        <.total id="net" label="Net" value={@totals.net} icon="hero-arrows-right-left" />
      </dl>
      <div
        id="transaction-count"
        role="status"
        class="scroll-mt-40 lg:scroll-mt-24 text-sm font-medium text-base-content/70"
      >
        {@totals.count} {if @totals.count == 1, do: "transaction", else: "transactions"}
      </div>
    </section>
    """
  end

  defp control_class do
    "block h-10 w-full min-w-0 rounded-lg border border-base-300 bg-base-100 px-2.5 text-sm text-base-content shadow-xs transition placeholder:text-base-content/45 focus:border-primary focus:outline-none focus:ring-2 focus:ring-primary/15"
  end

  attr :field, Phoenix.HTML.FormField, required: true
  attr :label, :string, required: true
  attr :options, :list, required: true

  defp select(assigns) do
    ~H"""
    <label class="mb-2 min-w-0 pt-1.5 pb-2 text-xs">
      <span class="mb-1 block text-base-content/65">{@label}</span>
      <select id={@field.id} name={@field.name} class={control_class()}>
        {Phoenix.HTML.Form.options_for_select(@options, @field.value)}
      </select>
    </label>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :icon, :string, required: true
  attr :value, :integer, required: true

  defp total(assigns) do
    ~H"""
    <div class={[
      "rounded-xl bg-base-100 p-4 ring-1 ring-base-300",
      @id == "net" && "col-span-2 sm:col-span-1"
    ]}>
      <dt class="flex items-center gap-2 text-sm text-base-content/70">
        <.icon name={@icon} class="size-4" /> {@label}
      </dt>
      <dd
        id={@id}
        class={[
          "mt-1 break-words text-lg font-semibold tracking-tight tabular-nums sm:text-2xl",
          @id != "money-out" && @value > 0 && "text-success"
        ]}
      >
        {if @id == "net" && @value > 0, do: "+"}{Money.format(@value)}
      </dd>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :transaction, :map, required: true
  attr :status, :atom, required: true
  slot :inner_block, required: true

  def row(assigns) do
    assigns = assign(assigns, :cents, Money.cents_from_decimal(assigns.transaction.amount))

    ~H"""
    <details
      id={@id}
      data-status={@status}
      class="group open:bg-base-200/30"
      phx-mounted={JS.ignore_attributes("open")}
    >
      <summary
        id={"expand-#{@transaction.id}"}
        class="grid cursor-pointer list-none grid-cols-[auto_1fr_auto] items-center gap-x-3 gap-y-1 px-3 py-3 text-sm transition hover:bg-base-200/60 focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary sm:grid-cols-[auto_6rem_1fr_10rem_8rem] sm:px-5 [&::-webkit-details-marker]:hidden"
      >
        <.icon
          name="hero-chevron-right"
          class="row-span-2 size-4 text-base-content/50 transition-transform group-open:rotate-90 sm:row-span-1"
        />
        <time
          datetime={@transaction.date}
          class="text-xs tabular-nums text-base-content/65 sm:text-sm"
        >
          {Calendar.strftime(@transaction.date, "%d/%m/%Y")}
        </time>
        <span class="col-start-2 row-start-2 truncate font-medium sm:col-start-auto sm:row-start-auto">
          {@transaction.description}
        </span>
        <span class="col-start-3 row-start-2 justify-self-end sm:col-start-auto sm:row-start-auto">
          <.status_badge status={@status} id={"status-#{@transaction.id}"} />
        </span>
        <span class={[
          "col-start-3 row-start-1 text-right font-semibold tabular-nums sm:col-start-auto sm:row-start-auto",
          @cents > 0 && "text-success"
        ]}>
          {if @cents > 0, do: "+"}{Money.format(@cents)}
        </span>
      </summary>
      <div class="space-y-4 px-4 pb-4 pt-2 sm:pl-12 sm:pr-5">
        <dl class="grid gap-x-5 gap-y-3 text-sm sm:grid-cols-3">
          <.detail label="Description" value={@transaction.description} />
          <.detail label="Bank reference" value={@transaction.transaction_id} />
          <.detail label="Value date" value={Calendar.strftime(@transaction.value_date, "%d/%m/%Y")} />
          <.detail label="Branch" value={@transaction.branch} />
          <.detail label="Conversion" value={@transaction.conversion_details} />
          <.detail label="Sender" value={@transaction.sender_details} />
          <.detail label="Additional information" value={@transaction.additional_information} />
        </dl>
        {render_slot(@inner_block)}
      </div>
    </details>
    """
  end

  defp detail(assigns) do
    ~H"""
    <div :if={@value} class="min-w-0">
      <dt class="mb-0.5 text-xs text-base-content/60">{@label}</dt>
      <dd class="whitespace-pre-line break-words">{@value}</dd>
    </div>
    """
  end

  attr :page, :integer, required: true
  attr :pages, :integer, required: true

  def pagination(assigns) do
    ~H"""
    <nav
      :if={@pages > 1}
      id="transaction-pages"
      aria-label="Transaction pages"
      class="flex flex-wrap items-center justify-center gap-1 text-sm"
    >
      <.page_link id="previous-page" page={@page - 1} disabled={@page == 1}>Previous</.page_link>
      <.page_link
        :for={number <- max(1, @page - 2)..min(@pages, @page + 2)}
        id={"page-#{number}"}
        page={number}
        current={number == @page}
      >
        {number}
      </.page_link>
      <.page_link id="next-page" page={@page + 1} disabled={@page == @pages}>Next</.page_link>
      <span class="ml-2 text-xs text-base-content/60">Page {@page} of {@pages}</span>
    </nav>
    """
  end

  attr :id, :string, required: true
  attr :page, :integer, required: true
  attr :current, :boolean, default: false
  attr :disabled, :boolean, default: false
  slot :inner_block, required: true

  defp page_link(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      phx-click="transaction_page"
      phx-value-page={@page}
      aria-current={@current && "page"}
      disabled={@disabled}
      class={[
        "rounded-lg px-3 py-2 transition disabled:opacity-40",
        if(@current, do: "bg-primary text-primary-content", else: "hover:bg-base-200")
      ]}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end
end
