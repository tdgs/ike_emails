defmodule IkeEmailsWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use IkeEmailsWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://hexdocs.pm/phoenix/scopes.html)"

  attr :active, :atom, default: nil, doc: "the page of the navigation to highlight"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <header class="border-b border-base-300 bg-base-100/80 backdrop-blur sticky top-0 z-10">
      <div class="mx-auto flex max-w-5xl flex-wrap items-center gap-x-3 gap-y-2 lg:gap-x-5 px-4 py-3 sm:px-6">
        <.link navigate={~p"/"} class="flex items-center gap-2 font-semibold tracking-tight">
          <.icon name="hero-document-check" class="size-5 text-primary" /> IkeEmails
        </.link>
        <nav class={[
          "order-last w-full items-center text-xs sm:flex sm:flex-wrap sm:justify-start sm:gap-1 sm:text-sm lg:order-none lg:flex-1",
          if(IkeEmails.Accounts.Scope.admin?(@current_scope),
            do: "grid grid-cols-3 text-center lg:[&>a]:px-2",
            else: "flex flex-wrap justify-between"
          )
        ]}>
          <%= if @current_scope do %>
            <.nav_link navigate={~p"/"} active={@active == :reconciliation} id="nav-reconciliation">
              Reconciliation
            </.nav_link>
            <.nav_link
              navigate={~p"/transactions"}
              active={@active == :transactions}
              id="nav-transactions"
            >
              Transactions
            </.nav_link>
            <.nav_link navigate={~p"/invoices"} active={@active == :invoices} id="nav-invoices">
              Invoices
            </.nav_link>
            <.nav_link navigate={~p"/statements"} active={@active == :statements} id="nav-statements">
              Statements
            </.nav_link>
            <.nav_link navigate={~p"/settings"} active={@active == :settings} id="nav-settings">
              Settings
            </.nav_link>
            <.nav_link
              :if={IkeEmails.Accounts.Scope.admin?(@current_scope)}
              href={~p"/admin"}
              active={@active == :admin}
              id="nav-admin"
            >
              Admin
            </.nav_link>
          <% end %>
        </nav>
        <div :if={@current_scope} class="ml-auto flex items-center gap-3 text-sm">
          <span
            id="current-user"
            title={@current_scope.user.email}
            class="hidden max-w-48 truncate text-base-content/60 sm:inline lg:max-w-28"
          >
            {@current_scope.user.email}
          </span>
          <.link
            href={~p"/logout"}
            method="delete"
            id="logout"
            class="rounded-md px-3 py-1.5 font-medium text-base-content/60 transition-colors hover:bg-base-200/60 hover:text-base-content"
          >
            Log out
          </.link>
        </div>
        <.theme_toggle />
      </div>
    </header>

    <main class="px-4 py-8 sm:px-6 lg:px-8">
      <div class="mx-auto max-w-5xl space-y-6">
        {render_slot(@inner_block)}
      </div>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  attr :navigate, :string, default: nil
  attr :href, :string, default: nil
  attr :active, :boolean, default: false
  attr :id, :string, required: true
  slot :inner_block, required: true

  defp nav_link(assigns) do
    ~H"""
    <.link
      navigate={@navigate}
      href={@href}
      id={@id}
      aria-current={@active && "page"}
      class={[
        "rounded-md px-1 py-1.5 font-medium transition-colors sm:px-3",
        if(@active,
          do: "bg-base-200 text-base-content",
          else: "text-base-content/60 hover:bg-base-200/60 hover:text-base-content"
        )
      ]}
    >
      {render_slot(@inner_block)}
    </.link>
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title="We can't find the internet"
        phx-disconnected={show(".phx-client-error #client-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        Attempting to reconnect
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title="Something went wrong!"
        phx-disconnected={show(".phx-server-error #server-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        Attempting to reconnect
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="card relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full">
      <div class="absolute w-1/3 h-full rounded-full border-1 border-base-200 bg-base-100 brightness-200 left-0 [[data-theme=light]_&]:left-1/3 [[data-theme=dark]_&]:left-2/3 transition-[left]" />

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end
end
