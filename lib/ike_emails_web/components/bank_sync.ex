defmodule IkeEmailsWeb.BankSync do
  @moduledoc "Bank sync controls and events shared by reconciliation and settings."
  use IkeEmailsWeb, :html

  alias IkeEmails.Bank.SyncRunner
  alias IkeEmails.Settings

  def init(socket) do
    if Phoenix.LiveView.connected?(socket), do: SyncRunner.subscribe(socket.assigns.current_scope)

    socket
    |> assign(:bank_form, to_form(%{}))
    |> assign(:bank_dialog, false)
    |> assign(:bank_error, nil)
    |> assign(:sync_attempt, 0)
    |> refresh()
  end

  def refresh(socket) do
    scope = socket.assigns.current_scope
    configured = Settings.bank_configured?(scope)
    status = SyncRunner.status(scope)
    socket = assign(socket, bank_configured: configured, bank_status: status)

    if status.run_id || !configured, do: close(socket), else: socket
  end

  def event("open", _, socket) do
    socket = refresh(socket)

    if socket.assigns.bank_configured and is_nil(socket.assigns.bank_status.run_id) do
      {:noreply, assign(socket, bank_dialog: true, bank_error: nil)}
    else
      {:noreply, socket}
    end
  end

  def event("start", %{"password" => password}, %{assigns: %{bank_dialog: true}} = socket)
      when is_binary(password) do
    case SyncRunner.start(socket.assigns.current_scope, password) do
      :ok ->
        {:noreply, socket |> close() |> refresh()}

      {:error, reason} ->
        {:noreply,
         socket
         |> refresh()
         |> update(:sync_attempt, &(&1 + 1))
         |> assign(:bank_error, error(reason))}
    end
  end

  def event(_, _, socket), do: {:noreply, close(socket)}

  defp close(socket), do: assign(socket, bank_dialog: false, bank_error: nil)

  def error(:invalid_password), do: "Incorrect application password. Please try again."
  def error(:locked), do: "Too many password attempts. Try again in 15 minutes."
  def error(:invalid_iban), do: "Enter a Greek IBAN starting with GR followed by 25 digits."
  def error(:invalid_credentials), do: "Enter your Alpha Bank username and password."
  def error(:already_running), do: "Please wait for the current bank operation to finish."

  def error(:undecryptable),
    do: "Your saved bank login could not be opened. Replace it in Settings."

  def error(_), do: "Bank settings are unavailable. Try again."

  attr :configured, :boolean, required: true
  attr :status, :map, required: true

  def button_control(assigns) do
    ~H"""
    <%= if @configured do %>
      <button
        id="sync-bank"
        type="button"
        phx-click="bank:open"
        disabled={@status.run_id != nil}
        class="inline-flex cursor-pointer items-center justify-center gap-2 rounded-lg border border-primary/25 bg-primary/5 px-3 py-2 text-sm font-semibold text-primary transition hover:bg-primary/15 focus-visible:outline-2 disabled:cursor-wait disabled:opacity-70"
      >
        <.icon
          name="hero-arrow-path"
          class={if @status.run_id, do: "size-4 motion-safe:animate-spin", else: "size-4"}
        />
        {if @status.run_id, do: "Syncing bank…", else: "Sync bank"}
      </button>
    <% else %>
      <.link
        id="setup-bank"
        navigate={~p"/settings#bank-account"}
        class="inline-flex items-center gap-2 rounded-lg px-3 py-2 text-sm font-semibold text-primary transition hover:bg-primary/10"
      >
        <.icon name="hero-building-library" class="size-4" /> Set up bank
      </.link>
    <% end %>
    """
  end

  attr :attempt, :integer, required: true
  attr :dialog, :boolean, required: true
  attr :error, :string, default: nil
  attr :form, :any, required: true
  attr :status, :map, required: true

  def panel(assigns) do
    assigns = assign(assigns, :result, assigns.status.last_result)

    ~H"""
    <div id="bank-sync-status" class="empty:hidden" role="status" aria-live="polite">
      <p
        :if={@status.run_id}
        id="bank-sync-running"
        class="my-3 flex items-center gap-2 text-sm text-primary"
      >
        <.icon name="hero-arrow-path" class="size-4 motion-safe:animate-spin" />
        Syncing with Alpha Bank. You can leave this page.
      </p>
      <div
        :if={@result}
        id="bank-sync-result"
        data-outcome={@result["outcome"]}
        class="my-3 rounded-xl border border-base-content/10 bg-base-100 px-4 py-3 text-sm"
      >
        <div class="flex flex-wrap items-center justify-between gap-2">
          <span class={[
            "inline-flex items-center gap-2 font-semibold",
            if(@result["outcome"] == "success", do: "text-success", else: "text-base-content")
          ]}>
            <.icon
              name={
                if @result["outcome"] == "success",
                  do: "hero-check-circle",
                  else: "hero-exclamation-triangle"
              }
              class="size-4"
            />
            {title(@result["outcome"])}
          </span>
          <time
            class="text-xs tabular-nums text-base-content/65"
            datetime={DateTime.to_iso8601(@status.completed_at)}
          >
            {Calendar.strftime(@status.completed_at, "%d %b %Y · %H:%M UTC")}
          </time>
        </div>
        <div :if={@result["created"]} class="mt-1 space-y-1 text-base-content/75">
          <p>
            {@result["created"]} new · {@result["existing"]} already imported
            <span :if={@result["outcome"] == "partial"}>
              · {@result["skipped"]} skipped · {@result["rejected"]} rejected · {@result["invalid"]} invalid
            </span>
          </p>
          <p>{statement(@result["statement"], @result["month"])}</p>
        </div>
        <p :if={@result["error"]} class="mt-1">{failure(@result["error"])}</p>
      </div>
    </div>
    <div
      :if={@dialog}
      id="bank-sync-dialog"
      role="dialog"
      aria-modal="true"
      aria-labelledby="bank-sync-title"
      phx-window-keydown="bank:cancel"
      phx-key="escape"
      phx-mounted={JS.push_focus() |> JS.focus(to: "#sync-password")}
      phx-remove={JS.pop_focus()}
      class="fixed inset-0 z-50 grid place-items-center overflow-y-auto bg-black/40 p-4 backdrop-blur-sm"
    >
      <.focus_wrap id="bank-sync-focus" class="w-full max-w-md rounded-2xl bg-base-100 p-6 shadow-xl">
        <h2 id="bank-sync-title" class="text-lg font-semibold">Sync Alpha Bank</h2>
        <p class="my-3 text-sm leading-6">
          Import the last 365 days of transactions and the latest monthly statement. You can leave this page while the sync runs.
        </p>
        <p class="mb-4 text-sm text-base-content/75">
          Signing in may end your active Alpha Bank session.
        </p>
        <.form for={@form} id="bank-sync-form" method="post" phx-submit="bank:start">
          <div id={"sync-input-#{@attempt}"}>
            <.input
              field={@form[:password]}
              id="sync-password"
              label="Application password"
              type="password"
              required
              autocomplete="current-password"
            />
          </div>
          <p :if={@error} role="alert" id="bank-sync-error" class="text-sm text-error">{@error}</p>
          <div class="mt-5 flex justify-end gap-3">
            <button
              id="cancel-bank-sync"
              type="button"
              phx-click="bank:cancel"
              class="cursor-pointer rounded-lg px-3 py-2 text-sm font-medium hover:bg-base-content/5"
            >
              Cancel
            </button>
            <button
              id="confirm-bank-sync"
              type="submit"
              phx-disable-with="Starting…"
              class="cursor-pointer rounded-lg bg-primary px-4 py-2 text-sm font-semibold text-primary-content transition hover:brightness-110 disabled:opacity-60"
            >
              Sync bank
            </button>
          </div>
        </.form>
      </.focus_wrap>
    </div>
    """
  end

  defp title("success"), do: "Bank synced"
  defp title("partial"), do: "Bank sync partially completed"
  defp title("interrupted"), do: "Bank sync interrupted"
  defp title(_), do: "Bank sync failed"

  defp statement("created", month), do: "#{month} statement downloaded."
  defp statement("replaced", month), do: "#{month} statement updated."
  defp statement("existing", month), do: "#{month} statement already saved."

  defp statement("storage_failed", month),
    do: "Could not save the #{month} statement. Sync again later."

  defp statement("failed", _), do: "Statement download failed. Sync again later."
  defp statement("unavailable", _), do: "No issued statement available."
  defp statement(_, _), do: "Statement download skipped."

  defp failure("credentials"),
    do: "Alpha Bank refused the login. Check your credentials in Settings before retrying."

  defp failure("busy"), do: "The bank account is in use. Sign out of Alpha Bank and try again."
  defp failure("browser"), do: "The browser could not start. Contact the server administrator."

  defp failure("challenge"),
    do: "Alpha Bank requested additional verification. Sign in at the bank first."

  defp failure("timeout"),
    do: "Login timed out. Check Alpha Bank for a verification request before retrying."

  defp failure("login"), do: "Could not sign in to Alpha Bank. Check your login before retrying."
  defp failure("balance"), do: "Could not verify the bank balances. Nothing was imported."

  defp failure("stopped"),
    do: "The bank ended the session. Sync again later to retrieve missing transactions."

  defp failure("interrupted"), do: "The sync stopped unexpectedly. You can safely sync again."
  defp failure(_), do: "Could not read the bank account. Check your IBAN and try again later."
end
