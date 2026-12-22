defmodule IkeEmailsWeb.ConsentHTML do
  use IkeEmailsWeb, :html

  def show(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <section class="mx-auto max-w-lg space-y-5 rounded-2xl bg-base-100 p-6 shadow-sm ring-1 ring-base-300">
        <.header>Connect an assistant</.header>
        <p class="break-words">
          <strong>{@client.name}</strong> wants access to the records of {@current_scope.user.email}.
        </p>
        <div class="space-y-2 text-sm">
          <p>The app supplies its own name. Check where your browser will return.</p>
          <%= if IkeEmails.MCP.OAuth.claude_hosted?(@client) do %>
            <p id="claude-hosted-consent">
              Only approve a connection you started in Claude. Claude connects through Anthropic’s cloud
              and can receive financial data at the access level you choose.
              Your browser will return to <span class="break-all font-mono">{@redirect_uri}</span>.
            </p>
          <% else %>
            <p>
              Only approve a connection you started on this device.
              Your browser will return to <span class="break-all font-mono">{@redirect_uri}</span>.
            </p>
          <% end %>
        </div>
        <.form for={@form} id="mcp-consent" action={~p"/oauth/consent"} class="space-y-4">
          <input type="hidden" name="view" value={@form[:view].value} />
          <label class="block text-sm font-medium">
            Access level
            <select
              id="mcp-level"
              aria-describedby="mcp-duration"
              name={@form[:level].name}
              class="mt-1 w-full rounded-lg border border-base-300 bg-base-100 px-3 py-2"
            >
              {Phoenix.HTML.Form.options_for_select(@levels, @form[:level].value)}
            </select>
          </label>
          <label :if={@admin_levels != []} class="block text-sm font-medium">
            Admin access
            <select
              id="mcp-admin-level"
              name={@form[:admin].name}
              class="mt-1 w-full rounded-lg border border-base-300 bg-base-100 px-3 py-2"
            >
              {Phoenix.HTML.Form.options_for_select(
                [{"No admin access", ""} | @admin_levels],
                @form[:admin].value
              )}
            </select>
          </label>
          <p id="mcp-duration" class="text-sm text-base-content/70">
            <%= if @renewable do %>
              This assistant can renew access for up to 90 days. Access ends after 30 days without renewal.
            <% else %>
              Access ends after 15 minutes. You’ll need to reconnect to continue.
            <% end %>
          </p>
          <ul class="space-y-2 text-sm">
            <li>
              <strong>Read only</strong>
              shares transactions, invoice details, proposals and summaries with the assistant.
            </li>
            <li :if={length(@levels) > 1}>
              <strong>Prepare for review</strong>
              also lets it upload drafts and propose matches or exemptions.
            </li>
            <li :if={length(@levels) > 2}>
              <strong>Direct editing</strong>
              also lets it save and edit invoices, reconcile payments and decide proposals without further approval.
            </li>
            <li :if={@admin_levels != []}>
              <strong>View users and invites</strong>
              shares the email and roles of every user, and the pending invites, with the assistant.
            </li>
            <li :if={length(@admin_levels) > 1}>
              <strong>Invite users</strong>
              also lets it create setup links. The assistant and its provider can see each link.
            </li>
          </ul>
          <.input
            :if={length(@levels) > 2 or length(@admin_levels) > 1}
            type="password"
            field={@form[:password]}
            autocomplete="current-password"
            label={
              if(length(@admin_levels) > 1,
                do: "IkeEmails password (required for direct editing or inviting users)",
                else: "IkeEmails password (required for direct editing only)"
              )
            }
          />
          <p class="text-sm text-base-content/70">
            You can revoke access in Settings. Signing out leaves this connection active.
          </p>
          <div class="flex justify-end gap-3">
            <.button
              id="mcp-allow"
              name="decision"
              value="allow"
              class="order-2 rounded-lg bg-primary px-4 py-2 text-primary-content hover:opacity-90"
            >
              Connect
            </.button>
            <.button
              id="mcp-deny"
              name="decision"
              value="deny"
              class="btn btn-primary btn-soft order-1"
            >
              Deny
            </.button>
          </div>
        </.form>
      </section>
    </Layouts.app>
    """
  end
end
