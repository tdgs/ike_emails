defmodule IkeEmails.Accounts do
  @moduledoc """
  The users. There is no sign-up: they are created with `mix user.create`, or
  `IkeEmails.Release.create_user/1` in production.
  """

  alias IkeEmails.Accounts.LoginThrottle
  alias IkeEmails.Accounts.User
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

  def get_user(id), do: Repo.get(User, id)

  def get_user!(id), do: Repo.get!(User, id)

  @doc """
  The user with that email and password, or `nil`. It is `nil` also while the user is
  locked out for too many wrong passwords, see `IkeEmails.Accounts.LoginThrottle`.
  """
  def get_user_by_email_and_password(email, password)
      when is_binary(email) and is_binary(password) do
    user = Repo.get_by(User, email: email |> String.trim() |> String.downcase())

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
