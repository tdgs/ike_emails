defmodule IkeEmailsWeb.SetupHTML do
  use IkeEmailsWeb, :html

  def new(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div id="setup-landing" class="mx-auto max-w-sm space-y-4 pt-8">
        <%= if @current_scope do %>
          <.header>Already signed in</.header>
          <p>Open the original setup link in a private window to create another account.</p>
        <% else %>
          <.header>Checking setup link…</.header>
          <.form for={@form} id="setup-preview" action={~p"/setup/preview"} hidden>
            <input id="setup-token" type="hidden" name="token" value="" />
          </.form>
          <noscript>Enable JavaScript and reopen the original setup link.</noscript>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  def edit(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto max-w-sm space-y-6 pt-8">
        <.header>
          Set your password
          <:subtitle><span class="break-all">{@email}</span></:subtitle>
        </.header>
        <.form for={@form} id="setup-form" action={~p"/setup"} class="space-y-2">
          <input type="hidden" name="token" value={@form[:token].value} />
          <p class="text-sm text-base-content/70">
            Use at least 12 characters and no more than 72 bytes.
          </p>
          <.input
            field={@form[:password]}
            id="setup-password"
            type="password"
            label="Password"
            autocomplete="new-password"
            required
          />
          <.input
            field={@form[:password_confirmation]}
            id="setup-password-confirmation"
            type="password"
            label="Confirm password"
            autocomplete="new-password"
            required
          />
          <.button id="setup-submit" class="btn btn-primary w-full">Set password</.button>
        </.form>
      </div>
    </Layouts.app>
    """
  end

  def invalid(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <p class="mx-auto max-w-sm pt-8" id="invalid-setup-link">
        This setup link is invalid or expired. Ask your admin for a new one.
      </p>
    </Layouts.app>
    """
  end
end
