defmodule IkeEmails.Settings.BankAccount do
  @moduledoc false

  import Ecto.Query
  alias IkeEmails.Accounts
  alias IkeEmails.Accounts.Scope
  alias IkeEmails.Bank.{Access, Credentials}
  alias IkeEmails.Repo
  alias IkeEmails.Settings.{SealedToken, UserSettings}

  def configured?(scope), do: Repo.exists?(query(scope))

  def set(scope, attrs, password) do
    Access.change(scope, fn ->
      with :ok <- Accounts.check_password(scope.user, password),
           {:ok, payload} <- encode(attrs) do
        store(scope, payload, password)
      end
    end)
  end

  def unseal(scope, password) do
    with {sealed, salt} <- read(scope),
         :ok <- Accounts.check_password(scope.user, password),
         {:ok, payload} <- SealedToken.unseal_bank(sealed, salt, password, Scope.user_id(scope)) do
      case Jason.decode(payload) do
        {:ok, %{"username" => u, "password" => p, "iban" => i}}
        when is_binary(u) and is_binary(p) and is_binary(i) ->
          {:ok, Credentials.new(u, p, i)}

        _ ->
          {:error, :undecryptable}
      end
    else
      nil -> {:error, :not_configured}
      {:error, reason} -> {:error, reason}
    end
  end

  def clear(scope) do
    Access.change(scope, fn ->
      Repo.update_all(from(s in UserSettings, where: s.user_id == ^Scope.user_id(scope)),
        set: [bank_credentials_sealed: nil, bank_credentials_salt: nil]
      )

      :ok
    end)
  end

  defp query(scope) do
    from s in UserSettings,
      where:
        s.user_id == ^Scope.user_id(scope) and
          not is_nil(s.bank_credentials_sealed) and not is_nil(s.bank_credentials_salt)
  end

  defp read(scope) do
    Repo.one(from s in query(scope), select: {s.bank_credentials_sealed, s.bank_credentials_salt})
  end

  defp store(scope, payload, password) do
    id = Scope.user_id(scope)
    {sealed, salt} = SealedToken.seal_bank(payload, password, id)

    settings = %UserSettings{
      user_id: id,
      bank_credentials_sealed: sealed,
      bank_credentials_salt: salt
    }

    Repo.insert!(settings,
      conflict_target: :user_id,
      on_conflict: {:replace, [:bank_credentials_sealed, :bank_credentials_salt, :updated_at]}
    )

    :ok
  end

  defp encode(%{"bank_username" => u, "bank_password" => p, "iban" => iban})
       when is_binary(u) and is_binary(p) and is_binary(iban) do
    iban = iban |> String.replace(" ", "") |> String.upcase()

    cond do
      not valid_iban?(iban) ->
        {:error, :invalid_iban}

      String.trim(u) == "" or p == "" or String.contains?(u <> p, ["\r", "\n", <<0>>]) ->
        {:error, :invalid_credentials}

      true ->
        {:ok, Jason.encode!(%{username: String.trim(u), password: p, iban: iban})}
    end
  end

  defp encode(_), do: {:error, :invalid_credentials}

  # The checksum of an IBAN: the digits, then GR as 1627 and the two check digits, mod 97
  defp valid_iban?(iban) do
    case Regex.run(~r/\AGR([0-9]{2})([0-9]{23})\z/, iban) do
      [_, check, rest] -> rem(String.to_integer(rest <> "1627" <> check), 97) == 1
      nil -> false
    end
  end
end
