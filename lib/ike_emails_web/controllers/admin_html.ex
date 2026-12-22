defmodule IkeEmailsWeb.AdminHTML do
  use IkeEmailsWeb, :html

  def new(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} active={:admin}>
      <div class="mx-auto max-w-2xl space-y-6">
        <.header>Admin</.header>
        <section class="rounded-xl border border-base-300 bg-base-100 p-5 sm:p-6">
          <h2 class="font-semibold">Create user</h2>
          <p class="mt-2 text-sm text-base-content/70">
            Share the setup link yourself. No email is sent. Creating another link for the same address invalidates the previous one.
          </p>
          <.form
            for={@form}
            id="admin-user-form"
            action={~p"/admin/users"}
            class="mt-4 sm:flex sm:items-start sm:gap-3"
          >
            <div class="grow">
              <.input
                field={@form[:email]}
                id="admin-user-email"
                type="email"
                label="Email"
                maxlength="160"
                required
              />
            </div>
            <.button id="admin-create-user" class="btn btn-primary w-full sm:mt-7 sm:w-auto">
              Create user
            </.button>
          </.form>
          <p class="mt-2 text-sm text-base-content/70">
            You can grant admin access after the user sets a password.
          </p>
        </section>

        <section
          id="admin-invitations"
          class="rounded-xl border border-base-300 bg-base-100 px-5 py-5 sm:px-6"
        >
          <h2 class="font-semibold">Pending invites</h2>
          <div class="mt-2 divide-y divide-base-300">
            <p
              :if={@invitations == []}
              id="admin-invitations-empty"
              class="py-3 text-sm text-base-content/60"
            >
              No pending invites.
            </p>
            <div
              :for={invitation <- @invitations}
              id={"admin-invitation-#{invitation.id}"}
              class="flex flex-wrap items-center justify-between gap-x-3 gap-y-1 py-4 last:pb-0"
            >
              <h3 class="min-w-0 break-all text-sm font-medium">{invitation.email}</h3>
              <p class="text-xs tabular-nums text-base-content/70">
                Expires
                <time datetime={DateTime.to_iso8601(invitation.expires_at)}>
                  {Calendar.strftime(invitation.expires_at, "%d %b %Y · %H:%M UTC")}
                </time>
              </p>
            </div>
          </div>
        </section>

        <section
          id="admin-users"
          class="rounded-xl border border-base-300 bg-base-100 px-5 py-5 sm:px-6"
        >
          <h2 class="font-semibold">User roles</h2>
          <div class="mt-2 divide-y divide-base-300">
            <p :if={@directory.users == []} class="py-3 text-sm text-base-content/60">
              No users found.
            </p>
            <div
              :for={user <- @directory.users}
              id={"admin-user-#{user.id}"}
              class="flex flex-wrap items-center justify-between gap-3 py-4 last:pb-0"
            >
              <div class="min-w-0">
                <h3 class="break-all text-sm font-medium">
                  {user.email}
                  <span :if={user.id == @current_scope.user.id} class="ml-1 text-base-content/60">
                    You
                  </span>
                </h3>
                <div class="mt-1.5 flex gap-1.5">
                  <span
                    :for={role <- user.roles}
                    class={[
                      "rounded-md px-2 py-0.5 text-xs font-medium",
                      if(role == :admin,
                        do: "bg-primary/10 text-primary",
                        else: "bg-base-200 text-base-content/70"
                      )
                    ]}
                  >
                    {role}
                  </span>
                </div>
              </div>
              <.form
                :if={user.id != @current_scope.user.id}
                for={@role_form}
                id={"admin-role-form-#{user.id}"}
                action={~p"/admin/users/#{user.id}/admin"}
              >
                <input type="hidden" name="page" value={@directory.page} />
                <%= if :admin in user.roles do %>
                  <.button
                    id={"revoke-admin-#{user.id}"}
                    name="decision"
                    value="revoke"
                    data-confirm={"Revoke admin access for #{user.email}?"}
                    class="btn btn-sm btn-soft btn-error"
                  >
                    Revoke admin
                  </.button>
                <% else %>
                  <.button
                    id={"grant-admin-#{user.id}"}
                    name="decision"
                    value="grant"
                    data-confirm={"Grant admin access to #{user.email}?"}
                    class="btn btn-sm btn-soft btn-primary"
                  >
                    Grant admin
                  </.button>
                <% end %>
              </.form>
            </div>
          </div>
          <nav
            :if={@directory.pages > 1}
            aria-label="User pages"
            class="mt-5 flex items-center gap-4 border-t border-base-300 pt-4 text-sm"
          >
            <span class="mr-auto text-base-content/70">
              Page {@directory.page} of {@directory.pages}
            </span>
            <.link
              :if={@directory.page > 1}
              href={~p"/admin?page=#{@directory.page - 1}"}
              class="text-primary hover:underline"
            >
              Previous
            </.link>
            <.link
              :if={@directory.page < @directory.pages}
              href={~p"/admin?page=#{@directory.page + 1}"}
              class="text-primary hover:underline"
            >
              Next
            </.link>
          </nav>
        </section>
      </div>
    </Layouts.app>
    """
  end

  def created(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} active={:admin}>
      <div class="mx-auto max-w-2xl space-y-6">
        <.header>Share setup link</.header>
        <section class="space-y-4 rounded-xl border border-base-300 bg-base-100 p-5 sm:p-6">
          <p>
            Send this link privately to <strong class="break-all">{@email}</strong>. Anyone with the link can set the password. It works once and expires in 24 hours.
          </p>
          <.input id="setup-link" name="setup_link" value={@link} label="Setup link" readonly />
          <div class="flex flex-wrap items-center gap-3">
            <.button id="copy-setup-link" variant="primary">
              <.icon name="hero-clipboard" class="size-4" /> Copy link
            </.button>
            <span id="copy-status" aria-live="polite" class="text-sm"></span>
          </div>
        </section>
        <.link href={~p"/admin"} class="text-sm font-medium text-primary hover:underline">
          Back to Admin
        </.link>
      </div>
    </Layouts.app>
    """
  end
end
