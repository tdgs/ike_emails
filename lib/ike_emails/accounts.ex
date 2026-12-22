defmodule IkeEmails.Accounts do
  @moduledoc """
  Accounts are created by operators or by accepting an admin invitation.
  """

  import Ecto.Query

  alias IkeEmails.Accounts.LoginThrottle
  alias IkeEmails.Accounts.Scope
  alias IkeEmails.Accounts.User
  alias IkeEmails.Accounts.UserInvitation
  alias IkeEmails.Repo

  # A future password change must call Settings.reseal_elorus_token/3 and seal the
  # bank credentials again (there is no function for that yet) in the same transaction.
  # On a reset without the old password use clear_elorus_token/1 and
  # clear_bank_credentials/1 instead.

  @doc """
  Creates a user from an `email` and a `password` (at least 12 characters).
  """
  def register_user(attrs) do
    %User{} |> User.registration_changeset(attrs) |> Repo.insert()
  end

  # The token must be unguessable: never take it from a request.
  def invite_user(scope, email, token \\ random_token()) do
    if Scope.admin?(scope) do
      changeset = User.invitation_changeset(%{email: if(is_binary(email), do: email)})

      if changeset.valid? do
        issue_invitation(Ecto.Changeset.get_field(changeset, :email), token)
      else
        {:error, %{changeset | action: :validate}}
      end
    else
      {:error, :forbidden}
    end
  end

  defp random_token, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp issue_invitation(email, token) do
    expires_at = DateTime.add(DateTime.utc_now(:second), 86_400, :second)

    Repo.insert!(
      %UserInvitation{
        email: email,
        token_hash: :crypto.hash(:sha256, token),
        expires_at: expires_at
      },
      on_conflict: {:replace, [:token_hash, :expires_at]},
      conflict_target: :email
    )

    {:ok, %{email: email, token: token, expires_at: expires_at}}
  end

  def invitation_email(token) do
    with {:ok, invitation} <- lookup_invitation(token, false) do
      if Repo.exists?(from u in User, where: u.email == ^invitation.email),
        do: {:error, :invalid_invitation},
        else: {:ok, invitation.email}
    end
  end

  def list_pending_invitations(scope) do
    if Scope.admin?(scope) do
      invitations =
        Repo.all(
          from i in UserInvitation,
            left_join: u in User,
            on: u.email == i.email,
            where: is_nil(u.id) and i.expires_at > ^DateTime.utc_now(:second),
            order_by: [asc: i.email],
            select: map(i, [:id, :email, :expires_at])
        )

      {:ok, invitations}
    else
      {:error, :forbidden}
    end
  end

  def accept_invitation(token, password) do
    Repo.transact(fn ->
      with {:ok, invitation} <- lookup_invitation(token, true) do
        attrs = %{email: invitation.email, password: if(is_binary(password), do: password)}

        case register_user(attrs) do
          {:ok, user} ->
            Repo.delete!(invitation)
            {:ok, user}

          {:error, changeset} ->
            if Keyword.has_key?(changeset.errors, :email),
              do: {:error, :invalid_invitation},
              else: {:error, changeset}
        end
      end
    end)
  end

  defp lookup_invitation(token, lock?) when is_binary(token) and byte_size(token) == 43 do
    query = from i in UserInvitation, where: i.token_hash == ^:crypto.hash(:sha256, token)
    query = if lock?, do: lock(query, "FOR UPDATE"), else: query

    with %UserInvitation{} = invitation <- Repo.one(query),
         :gt <- DateTime.compare(invitation.expires_at, DateTime.utc_now(:second)) do
      {:ok, invitation}
    else
      _ -> {:error, :invalid_invitation}
    end
  end

  defp lookup_invitation(_, _), do: {:error, :invalid_invitation}

  def get_user(id), do: Repo.get(User, id)

  def get_user!(id), do: Repo.get!(User, id)

  @page_size 50

  def paginate_users(scope, page) do
    if Scope.admin?(scope) do
      pages = max(1, ceil(Repo.aggregate(User, :count) / @page_size))
      page = page |> max(1) |> min(pages)

      users =
        Repo.all(
          from u in User,
            order_by: [asc: u.email, asc: u.id],
            limit: @page_size,
            offset: ^((page - 1) * @page_size),
            select: map(u, [:id, :email, :roles])
        )

      {:ok, %{users: users, page: page, pages: pages}}
    else
      {:error, :forbidden}
    end
  end

  def set_user_admin(scope, target_id, enabled?)
      when is_integer(target_id) and target_id > 0 and is_boolean(enabled?) do
    cond do
      not Scope.admin?(scope) -> {:error, :forbidden}
      Scope.user_id(scope) == target_id -> {:error, :self}
      true -> Repo.transact(fn -> update_admin(Scope.user_id(scope), target_id, enabled?) end)
    end
  end

  # Lock in the same order even when two admins try to revoke each other.
  defp update_admin(actor_id, target_id, enabled?) do
    ids = [actor_id, target_id]

    users =
      Repo.all(from u in User, where: u.id in ^ids, order_by: u.id, lock: "FOR UPDATE")
      |> Map.new(&{&1.id, &1})

    cond do
      not Scope.admin?(Scope.for_user(users[actor_id])) -> {:error, :forbidden}
      target = users[target_id] -> set_admin(target, enabled?)
      true -> {:error, :not_found}
    end
  end

  @doc "Operator-only bootstrap for the first admin."
  def promote_admin(email) do
    email = email |> String.trim() |> String.downcase()

    Repo.transact(fn ->
      case Repo.one(from u in User, where: u.email == ^email, lock: "FOR UPDATE") do
        nil -> {:error, :not_found}
        user -> set_admin(user, true)
      end
    end)
  end

  defp set_admin(user, enabled?) do
    if :admin in user.roles == enabled? do
      {:ok, user}
    else
      roles = if enabled?, do: user.roles ++ [:admin], else: List.delete(user.roles, :admin)
      user |> Ecto.Changeset.change(roles: roles) |> Repo.update()
    end
  end

  @doc """
  The user with that email and password, or `nil`. It is `nil` also while the user is
  locked out for too many wrong passwords, see `IkeEmails.Accounts.LoginThrottle`.
  """
  def get_user_by_email_and_password(email, password)
      when is_binary(email) and is_binary(password) do
    # Postgres refuses a NUL byte in a text parameter, and no email of a user has one
    user =
      if not String.contains?(email, "\0"),
        do: Repo.get_by(User, email: email |> String.trim() |> String.downcase())

    cond do
      # The time of a check is spent all the same, so that the answer does not tell
      # that the email is a user's
      user && LoginThrottle.attempt(user.id) == :locked ->
        User.valid_password?(nil, password)
        nil

      User.valid_password?(user, password) ->
        LoginThrottle.succeeded(user.id)
        user

      true ->
        nil
    end
  end

  def get_user_by_email_and_password(_email, _password), do: nil

  @doc """
  Checks the password of a user who is logged in, for the forms that ask for it again.
  The guesses are counted with those of the login, see `IkeEmails.Accounts.LoginThrottle`.

  Returns `:ok`, `{:error, :invalid_password}` or `{:error, :locked}`.
  """
  def check_password(%User{} = user, password) do
    cond do
      LoginThrottle.attempt(user.id) == :locked ->
        {:error, :locked}

      is_binary(password) and byte_size(password) <= 72 and User.valid_password?(user, password) ->
        LoginThrottle.succeeded(user.id)
        :ok

      true ->
        {:error, :invalid_password}
    end
  end
end
