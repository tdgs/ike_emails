defmodule IkeEmails.Settings.BankAccountTest do
  use IkeEmails.DataCase, async: true

  import IkeEmails.Fixtures

  alias IkeEmails.Chrome.Secret
  alias IkeEmails.Settings
  alias IkeEmails.Settings.{SealedToken, UserSettings}

  setup :create_user_scope

  defp encrypted(scope) do
    Repo.one!(
      from s in UserSettings,
        where: s.user_id == ^scope.user.id,
        select: {s.bank_credentials_sealed, s.bank_credentials_salt}
    )
  end

  test "credentials use a separate purpose and never appear in ordinary settings", %{scope: scope} do
    settings_fixture(scope)
    password = valid_user_password()
    attrs = bank_attrs()
    assert :ok = Settings.set_bank_credentials(scope, attrs, password)
    assert Settings.bank_configured?(scope)
    settings = Settings.get_settings(scope)
    assert settings.bank_credentials_set
    assert settings.elorus_token_set
    assert settings.business_name == "Test Business"
    refute settings.bank_credentials_sealed
    refute settings.bank_credentials_salt
    refute Repo.get_by!(UserSettings, user_id: scope.user.id).bank_credentials_sealed
    {sealed, salt} = encrypted(scope)
    for value <- Map.values(attrs), do: refute(sealed =~ value)
    assert {:error, :undecryptable} = SealedToken.unseal(sealed, salt, password, scope.user.id)
    assert {:ok, creds} = Settings.unseal_bank_credentials(scope, password)
    assert Secret.reveal(creds.password) == attrs["bank_password"]
    assert Secret.reveal(creds.username) == attrs["bank_username"]
    assert Secret.reveal(creds.iban) == attrs["iban"]
    assert {:ok, _} = Settings.unseal_elorus_credentials(scope, password)
    assert :ok = Settings.clear_bank_credentials(scope)
    assert {nil, nil} = encrypted(scope)
    assert {:error, :not_configured} = Settings.unseal_bank_credentials(scope, password)
    assert Settings.elorus_configured?(scope)
  end

  test "cannot copy ciphertext across users or modify it", %{scope: scope} do
    other = user_scope_fixture()
    password = valid_user_password()
    :ok = Settings.set_bank_credentials(scope, bank_attrs(), password)
    {sealed, salt} = encrypted(scope)

    assert {:error, :undecryptable} =
             SealedToken.unseal_bank(sealed, salt, password, other.user.id)

    assert {:error, :undecryptable} =
             SealedToken.unseal_bank(sealed <> "x", salt, password, scope.user.id)

    refute Settings.bank_configured?(other)
    assert :ok = Settings.clear_bank_credentials(other)
    assert Settings.bank_configured?(scope)
  end

  test "rejects invalid input and requires the app password for replacement and unlocking", %{
    scope: scope
  } do
    attrs = bank_attrs()
    password = valid_user_password()

    assert {:error, :invalid_iban} =
             Settings.set_bank_credentials(scope, %{attrs | "iban" => "x"}, password)

    # One digit off the fixture: the checksum fails
    assert {:error, :invalid_iban} =
             Settings.set_bank_credentials(
               scope,
               %{attrs | "iban" => "GR1601101250000000012300696"},
               password
             )

    assert {:error, :invalid_credentials} = Settings.set_bank_credentials(scope, %{}, password)
    assert :ok = Settings.set_bank_credentials(scope, attrs, password)
    old = encrypted(scope)
    assert {:error, :invalid_password} = Settings.set_bank_credentials(scope, attrs, "invalid")
    assert {:error, :invalid_password} = Settings.unseal_bank_credentials(scope, "invalid")
    assert encrypted(scope) == old
  end

  test "repeated incorrect app passwords are throttled", %{scope: scope} do
    for _ <- 1..10 do
      assert {:error, :invalid_password} =
               Settings.set_bank_credentials(scope, bank_attrs(), "wrong")
    end

    assert {:error, :locked} =
             Settings.set_bank_credentials(scope, bank_attrs(), valid_user_password())

    refute Settings.bank_configured?(scope)
  end

  test "the guesses through the Elorus form are counted too", %{scope: scope} do
    for _ <- 1..10 do
      assert {:error, :invalid_password} =
               Settings.set_elorus_token(scope, "a-token-123", "wrong")
    end

    assert {:error, :invalid_password} =
             Settings.set_elorus_token(scope, "a-token-123", valid_user_password())

    assert {:error, :locked} =
             Settings.set_bank_credentials(scope, bank_attrs(), valid_user_password())
  end
end
