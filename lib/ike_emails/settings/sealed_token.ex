defmodule IkeEmails.Settings.SealedToken do
  @moduledoc """
  Seals an Elorus API key or a bank login for storage. Each is encrypted
  (XChaCha20-Poly1305, with `Plug.Crypto.MessageEncryptor`) under a key that
  needs two secrets:

      key = HMAC-SHA256(server key, PBKDF2-SHA256(password, salt, iterations))

  A dump of the database alone is useless, as it lacks the server key. With the
  server key too, the password of the user still has to be guessed, and each
  guess costs the iterations of PBKDF2.

  The sealed value is `"<id of the server key>.XCP.<ciphertext>"`. The user id
  and purpose are authenticated with it. Copying ciphertext between users or
  between integrations fails authentication. The original Elorus format is unchanged.

  The server key is read at every call from the configuration (see
  `config/runtime.exs`), as a list of one `{id, key}`; the first of the list seals:

      config :ike_emails, #{inspect(__MODULE__)},
        keys: [{"1", <<32 bytes>>}],
        iterations: 600_000

  A new server key requires users to re-enter both integrations’ credentials
  (see "Deploying" in the README). The id is kept in the sealed value, so that a value
  of another key is told apart from a wrong password.
  """

  alias Plug.Crypto.KeyGenerator
  alias Plug.Crypto.MessageEncryptor

  @key_bytes 32
  @salt_bytes 16
  @elorus "ike_emails:elorus_api_token:v1:"
  @bank "ike_emails:bank_credentials:v1:"

  @doc """
  The API key as it is sent to Elorus: spaces around it are trimmed, and what is
  left is 8 to 200 printable ASCII characters, with no space. Anything else
  (a line break in a pasted key, say) would end up in a header, and Mint echoes
  the value of an invalid header in its error.

  Returns `{:ok, token}` or `{:error, :invalid_token}`.
  """
  def normalize_token(token) when is_binary(token) do
    token = String.trim(token)

    if String.match?(token, ~r/\A[\x21-\x7E]{8,200}\z/),
      do: {:ok, token},
      else: {:error, :invalid_token}
  end

  def normalize_token(_token), do: {:error, :invalid_token}

  @doc """
  Seals the token of the user, under the key of the server and the password. A
  new salt is made at every call.

  Returns `{sealed, salt}`, which are kept together.
  """
  def seal(token, password, user_id), do: encrypt(token, password, @elorus <> to_string(user_id))

  def seal_bank(payload, password, user_id),
    do: encrypt(payload, password, @bank <> to_string(user_id))

  defp encrypt(token, password, aad) when is_binary(token) and is_binary(password) do
    {key_id, server_key} = keys!() |> List.first()

    salt = :crypto.strong_rand_bytes(@salt_bytes)
    key = derive_key(password, salt, server_key)
    ciphertext = MessageEncryptor.encrypt(token, aad, key, key)

    {key_id <> "." <> ciphertext, Base.url_encode64(salt, padding: false)}
  end

  @doc """
  Opens what `seal/3` made. A wrong password, a value that was changed, one that
  was sealed for another user and one whose server key is gone are all
  `{:error, :undecryptable}`.
  """
  def unseal(sealed, salt, password, user_id),
    do: decrypt(sealed, salt, password, @elorus <> to_string(user_id))

  def unseal_bank(sealed, salt, password, user_id),
    do: decrypt(sealed, salt, password, @bank <> to_string(user_id))

  defp decrypt(sealed, salt, password, aad)
       when is_binary(sealed) and is_binary(salt) and is_binary(password) do
    with [key_id, "XCP." <> _ = ciphertext] <- String.split(sealed, ".", parts: 2),
         {_id, server_key} <- List.keyfind(keys!(), key_id, 0),
         {:ok, salt} <- Base.url_decode64(salt, padding: false),
         key = derive_key(password, salt, server_key),
         {:ok, token} <- MessageEncryptor.decrypt(ciphertext, aad, key, key) do
      {:ok, token}
    else
      _ -> {:error, :undecryptable}
    end
  end

  defp decrypt(_sealed, _salt, _password, _aad), do: {:error, :undecryptable}

  defp derive_key(password, salt, server_key) do
    password
    |> KeyGenerator.generate(salt, iterations: iterations(), length: @key_bytes, digest: :sha256)
    |> then(&:crypto.mac(:hmac, :sha256, server_key, &1))
  end

  defp iterations, do: Keyword.fetch!(config(), :iterations)

  defp keys! do
    case Keyword.get(config(), :keys) do
      [_ | _] = keys ->
        Enum.each(keys, &check_key!/1)
        keys

      _ ->
        raise ArgumentError,
              "no server key to seal the API keys with, see SETTINGS_ENCRYPTION_KEY in config/runtime.exs"
    end
  end

  # What is wrong is told without the key
  defp check_key!({id, key})
       when is_binary(id) and id != "" and is_binary(key) and byte_size(key) == @key_bytes do
    if String.contains?(id, "."), do: raise(ArgumentError, "the id of a server key has a dot")
  end

  defp check_key!(_key) do
    raise ArgumentError,
          "a server key to seal the API keys with must be {id, key}, a key of #{@key_bytes} bytes"
  end

  defp config, do: Application.fetch_env!(:ike_emails, __MODULE__)
end
