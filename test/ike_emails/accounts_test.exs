defmodule IkeEmails.AccountsTest do
  use IkeEmails.DataCase, async: true

  import IkeEmails.Fixtures

  alias IkeEmails.Accounts
  alias IkeEmails.Accounts.Scope
  alias IkeEmails.Accounts.User
  alias IkeEmails.Accounts.UserInvitation

  @password "a long enough password"

  describe "register_user/1" do
    test "stores a user with a hashed password" do
      assert {:ok, user} = Accounts.register_user(%{email: "me@example.com", password: @password})

      assert user.email == "me@example.com"
      assert user.password == nil
      assert "$2" <> _ = user.hashed_password
      refute user.hashed_password =~ @password
      assert %User{id: id} = Repo.get_by!(User, email: "me@example.com")
      assert id == user.id
    end

    test "always starts with just the user role even when given roles" do
      for attrs <- [
            %{email: "one@example.com", password: @password, roles: [:user, :admin]},
            %{"email" => "two@example.com", "password" => @password, "roles" => ["user", "admin"]}
          ] do
        assert {:ok, %User{roles: [:user]} = user} = Accounts.register_user(attrs)
        assert Accounts.get_user!(user.id).roles == [:user]
      end
    end

    test "trims and downcases the email" do
      assert {:ok, user} =
               Accounts.register_user(%{email: "  Me@Example.COM ", password: @password})

      assert user.email == "me@example.com"
    end

    test "works with string keys, as the params of a request" do
      assert {:ok, %{email: "me@example.com"}} =
               Accounts.register_user(%{"email" => "me@example.com", "password" => @password})
    end

    test "requires an email and a password" do
      assert {:error, changeset} = Accounts.register_user(%{})

      assert %{email: ["can't be blank"], password: ["can't be blank"]} = errors_on(changeset)
      assert Repo.aggregate(User, :count) == 0
    end

    test "requires a blank-free email with an @ sign" do
      for email <- ["no-at-sign", "with space@example.com", "two@@example.com", "@example.com"] do
        assert {:error, changeset} = Accounts.register_user(%{email: email, password: @password})
        assert %{email: ["must have the @ sign and no spaces"]} = errors_on(changeset)
      end
    end

    test "limits the length of the email" do
      email = String.duplicate("a", 150) <> "@example.com"

      assert {:error, changeset} = Accounts.register_user(%{email: email, password: @password})
      assert %{email: ["should be at most 160 character(s)"]} = errors_on(changeset)
    end

    test "requires a password of at least 12 characters" do
      assert {:error, changeset} =
               Accounts.register_user(%{email: "me@example.com", password: "short"})

      assert %{password: ["should be at least 12 character(s)"]} = errors_on(changeset)

      assert {:ok, _user} =
               Accounts.register_user(%{email: "me@example.com", password: "exactly12chr"})
    end

    test "limits the password to the 72 bytes bcrypt reads" do
      assert {:ok, _user} =
               Accounts.register_user(%{
                 email: "a@example.com",
                 password: String.duplicate("a", 72)
               })

      assert {:error, changeset} =
               Accounts.register_user(%{
                 email: "b@example.com",
                 password: String.duplicate("a", 73)
               })

      assert %{password: ["should be at most 72 byte(s)"]} = errors_on(changeset)

      # 37 characters, 74 bytes
      assert {:error, changeset} =
               Accounts.register_user(%{
                 email: "c@example.com",
                 password: String.duplicate("é", 37)
               })

      assert %{password: ["should be at most 72 byte(s)"]} = errors_on(changeset)
    end

    test "does not hash an invalid password" do
      changeset =
        User.registration_changeset(%User{}, %{email: "nope", password: "a long enough password"})

      refute changeset.valid?
      refute Map.has_key?(changeset.changes, :hashed_password)
    end

    test "refuses an email that is taken, whatever its case" do
      user_fixture(%{email: "me@example.com"})

      assert {:error, changeset} =
               Accounts.register_user(%{email: "me@example.com", password: @password})

      assert %{email: ["has already been taken"]} = errors_on(changeset)

      assert {:error, changeset} =
               Accounts.register_user(%{email: "ME@Example.com", password: @password})

      assert %{email: ["has already been taken"]} = errors_on(changeset)
    end

    test "the database refuses an email that is taken too" do
      user = user_fixture()

      changeset =
        %User{}
        |> User.registration_changeset(%{email: "fresh@example.com", password: @password})
        # Skips the check of the changeset, as a race between two requests would
        |> Ecto.Changeset.put_change(:email, user.email)

      assert {:error, changeset} = Repo.insert(changeset)
      assert %{email: ["has already been taken"]} = errors_on(changeset)
    end
  end

  describe "promote_admin/1" do
    test "normalizes the address and adds admin only once without changing the login" do
      user = user_fixture(%{email: "me@example.com"})
      refute Scope.admin?(user_scope_fixture(user))

      for email <- ["  ME@Example.COM ", user.email] do
        assert {:ok, %User{roles: [:user, :admin]} = admin} = Accounts.promote_admin(email)
        assert admin.id == user.id
        assert Scope.admin?(user_scope_fixture(admin))
      end

      assert %User{roles: [:user, :admin]} =
               Accounts.get_user_by_email_and_password(user.email, valid_user_password())
    end

    test "does not create an account for an unknown email" do
      assert {:error, :not_found} = Accounts.promote_admin("missing@example.com")
      refute Repo.exists?(User)
    end
  end

  defp admin_scope do
    user = user_fixture()
    {:ok, admin} = Accounts.promote_admin(user.email)
    user_scope_fixture(admin)
  end

  describe "invitations" do
    test "requires an admin even before validating the address" do
      for scope <- [nil, user_scope_fixture()], email <- ["new@example.com", nil] do
        assert {:error, :forbidden} = Accounts.invite_user(scope, email)
      end

      refute Repo.exists?(UserInvitation)
    end

    test "rejects an address with a control character" do
      scope = admin_scope()

      for char <- ["\0", "\e", "\x7F"],
          email <- ["ne#{char}w@example.com", "new@exam#{char}ple.com"] do
        assert {:error, changeset} = Accounts.invite_user(scope, email)
        assert %{email: ["must have the @ sign and no spaces"]} = errors_on(changeset)
      end

      refute Repo.exists?(UserInvitation)
    end

    test "stores only the digest and lets the recipient preview without registering" do
      scope = admin_scope()
      earliest = DateTime.add(DateTime.utc_now(:second), 86_400, :second)

      assert {:ok, %{email: "new@example.com", token: token, expires_at: expiry}} =
               Accounts.invite_user(scope, " New@Example.COM ")

      latest = DateTime.add(DateTime.utc_now(:second), 86_400, :second)
      assert DateTime.compare(expiry, earliest) != :lt
      assert DateTime.compare(expiry, latest) != :gt
      assert {:ok, <<_::256>>} = Base.url_decode64(token, padding: false)

      invitation = Repo.one!(UserInvitation)
      assert invitation.email == "new@example.com"
      assert invitation.token_hash == :crypto.hash(:sha256, token)
      assert invitation.expires_at == expiry
      refute token in Map.values(invitation)

      for _ <- 1..2 do
        assert {:ok, "new@example.com"} = Accounts.invitation_email(token)
      end

      refute Repo.get_by(User, email: invitation.email)
      refute Accounts.get_user_by_email_and_password(invitation.email, @password)
    end

    test "stores the digest of a token supplied by the server, which can be redeemed" do
      token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      assert {:ok, %{token: ^token}} =
               Accounts.invite_user(admin_scope(), "new@example.com", token)

      assert Repo.one!(UserInvitation).token_hash == :crypto.hash(:sha256, token)

      assert {:ok, %User{email: "new@example.com"}} =
               Accounts.accept_invitation(token, @password)
    end

    test "reissuing for the same address replaces the old link" do
      scope = admin_scope()
      {:ok, first} = Accounts.invite_user(scope, "new@example.com")
      {:ok, second} = Accounts.invite_user(scope, " NEW@example.com ")

      assert Repo.aggregate(UserInvitation, :count) == 1
      assert_invalid_invitation(first.token)
      assert {:ok, "new@example.com"} = Accounts.invitation_email(second.token)
    end

    test "rejects a link expiring this second and unknown or malformed tokens" do
      {:ok, invite} = Accounts.invite_user(admin_scope(), "new@example.com")
      Repo.update_all(UserInvitation, set: [expires_at: DateTime.utc_now(:second)])

      for token <- [invite.token, String.duplicate("x", 43), "", "short", nil, 1, %{}] do
        assert_invalid_invitation(token)
      end

      refute Repo.get_by(User, email: invite.email)
    end

    test "allows password retries but not replay after registration" do
      {:ok, %{token: token}} = Accounts.invite_user(admin_scope(), "new@example.com")

      for password <- ["short", String.duplicate("é", 37), nil, %{}] do
        assert {:error, changeset} = Accounts.accept_invitation(token, password)
        assert %{password: [_ | _]} = errors_on(changeset)
        assert {:ok, "new@example.com"} = Accounts.invitation_email(token)
      end

      assert {:ok, %User{email: "new@example.com", roles: [:user]}} =
               Accounts.accept_invitation(token, @password)

      refute Repo.exists?(UserInvitation)
      assert_invalid_invitation(token)
    end

    test "cannot change the password of an account registered after the invitation" do
      {:ok, invite} = Accounts.invite_user(admin_scope(), "new@example.com")

      {:ok, user} =
        Accounts.register_user(%{email: invite.email, password: valid_user_password()})

      assert_invalid_invitation(invite.token)
      refute Accounts.get_user_by_email_and_password(user.email, @password)
      assert Accounts.get_user_by_email_and_password(user.email, valid_user_password()) == user
    end

    test "only one concurrent redemption sets the password" do
      {:ok, invite} = Accounts.invite_user(admin_scope(), "new@example.com")

      results =
        [@password, valid_user_password()]
        |> Task.async_stream(fn password ->
          {Accounts.accept_invitation(invite.token, password), password}
        end)
        |> Enum.sort()

      assert [
               {:ok, {{:error, :invalid_invitation}, loser}},
               {:ok, {{:ok, %User{id: id}}, winner}}
             ] = results

      assert %User{id: ^id} = Accounts.get_user_by_email_and_password(invite.email, winner)
      refute Accounts.get_user_by_email_and_password(invite.email, loser)
    end
  end

  describe "list_pending_invitations/1" do
    test "requires an admin" do
      for scope <- [nil, user_scope_fixture()] do
        assert {:error, :forbidden} = Accounts.list_pending_invitations(scope)
      end
    end

    test "lists only redeemable invitations by email, without the digest" do
      scope = admin_scope()

      for name <- ~w(z a expired taken) do
        {:ok, _} = Accounts.invite_user(scope, "#{name}@example.com")
      end

      Repo.update_all(
        from(i in UserInvitation, where: i.email == "expired@example.com"),
        set: [expires_at: DateTime.utc_now(:second)]
      )

      user_fixture(%{email: "taken@example.com"})

      assert {:ok, invitations} = Accounts.list_pending_invitations(scope)
      assert Enum.map(invitations, & &1.email) == ["a@example.com", "z@example.com"]

      for invitation <- invitations do
        assert invitation |> Map.keys() |> Enum.sort() == [:email, :expires_at, :id]
      end
    end

    test "shows a reissued invitation once, until it is accepted" do
      scope = admin_scope()
      {:ok, _} = Accounts.invite_user(scope, "new@example.com")
      Repo.update_all(UserInvitation, set: [expires_at: DateTime.utc_now(:second)])
      {:ok, %{token: token, expires_at: expiry}} = Accounts.invite_user(scope, "new@example.com")

      assert {:ok, [%{email: "new@example.com", expires_at: ^expiry}]} =
               Accounts.list_pending_invitations(scope)

      {:ok, _} = Accounts.accept_invitation(token, @password)
      assert {:ok, []} = Accounts.list_pending_invitations(scope)
    end
  end

  defp assert_invalid_invitation(token) do
    assert {:error, :invalid_invitation} = Accounts.invitation_email(token)
    assert {:error, :invalid_invitation} = Accounts.accept_invitation(token, @password)
  end

  describe "set_user_admin/3" do
    test "grant and revoke are idempotent and preserve the login" do
      scope = admin_scope()
      user = user_fixture()

      for {enabled, roles} <- [{true, [:user, :admin]}, {false, [:user]}], _ <- 1..2 do
        assert {:ok, %User{roles: ^roles}} = Accounts.set_user_admin(scope, user.id, enabled)
        assert Accounts.get_user!(user.id).roles == roles
      end

      assert Accounts.get_user_by_email_and_password(user.email, valid_user_password()).id ==
               user.id
    end

    test "rejects changes by non-admins, changes to oneself and unknown targets" do
      admin = admin_scope()
      regular = user_scope_fixture()
      target = user_fixture()

      for enabled <- [true, false] do
        assert {:error, :self} = Accounts.set_user_admin(admin, admin.user.id, enabled)
        assert {:error, :not_found} = Accounts.set_user_admin(admin, target.id + 1, enabled)

        for scope <- [nil, regular] do
          assert {:error, :forbidden} = Accounts.set_user_admin(scope, target.id, enabled)
        end
      end

      assert Accounts.get_user!(admin.user.id).roles == [:user, :admin]
      assert Accounts.get_user!(target.id).roles == [:user]
    end

    test "two admins cannot revoke each other with previously loaded scopes" do
      first = admin_scope()
      second = admin_scope()

      results =
        [{first, second.user.id}, {second, first.user.id}]
        |> Task.async_stream(fn {scope, id} -> Accounts.set_user_admin(scope, id, false) end)
        |> Enum.sort()

      assert [{:ok, {:error, :forbidden}}, {:ok, {:ok, %User{roles: [:user]}}}] = results
      assert Enum.sort(Repo.all(from u in User, select: u.roles)) == [[:user], [:user, :admin]]
    end
  end

  describe "paginate_users/2" do
    test "denies anonymous and regular callers" do
      for scope <- [nil, user_scope_fixture()] do
        assert {:error, :forbidden} = Accounts.paginate_users(scope, 1)
      end
    end

    test "clamps pages and lists only established users' ids, emails and roles in email order" do
      scope = admin_scope()
      {:ok, _} = Accounts.invite_user(scope, "pending@example.com")
      now = DateTime.utc_now(:second)

      rows =
        for n <- 59..10//-1 do
          %{
            email: "member#{n}@example.com",
            hashed_password: scope.user.hashed_password,
            inserted_at: now,
            updated_at: now
          }
        end

      {50, members} = Repo.insert_all(User, rows, returning: [:id, :email, :roles])
      assert {:ok, %{page: 1, pages: 2, users: first}} = Accounts.paginate_users(scope, 0)
      assert {:ok, %{page: 2, pages: 2, users: last}} = Accounts.paginate_users(scope, 99)

      expected = Enum.sort_by(members, & &1.email)
      assert first == Enum.map(expected, &Map.take(&1, [:id, :email, :roles]))
      assert last == [Map.take(scope.user, [:id, :email, :roles])]
    end
  end

  describe "get_user_by_email_and_password/2" do
    setup do
      %{user: user_fixture(%{email: "me@example.com", password: @password})}
    end

    test "returns the user for the right password", %{user: user} do
      assert %User{id: id} = Accounts.get_user_by_email_and_password("me@example.com", @password)
      assert id == user.id
    end

    test "does not care about the case of the email or the spaces around it", %{user: user} do
      assert %User{id: id} =
               Accounts.get_user_by_email_and_password("  ME@example.com ", @password)

      assert id == user.id
    end

    test "is nil for a wrong password" do
      assert Accounts.get_user_by_email_and_password("me@example.com", "not the password") == nil
      assert Accounts.get_user_by_email_and_password("me@example.com", @password <> " ") == nil
      assert Accounts.get_user_by_email_and_password("me@example.com", "") == nil
    end

    test "refuses even the right password after 10 wrong ones" do
      for _guess <- 1..10,
          do: assert(Accounts.get_user_by_email_and_password("me@example.com", "wrong") == nil)

      assert Accounts.get_user_by_email_and_password("me@example.com", @password) == nil
    end

    test "counts guesses that are sent at the same time" do
      1..20
      |> Task.async_stream(fn _guess ->
        Accounts.get_user_by_email_and_password("me@example.com", "wrong")
      end)
      |> Stream.run()

      assert Accounts.get_user_by_email_and_password("me@example.com", @password) == nil
    end

    test "starts a new window once 15 minutes have passed since the first" do
      alias IkeEmails.Accounts.LoginThrottle

      id = -System.unique_integer([:positive])
      long_ago = System.monotonic_time(:millisecond) - :timer.minutes(16)
      :ets.insert(LoginThrottle, {id, 10, long_ago})

      assert LoginThrottle.attempt(id) == :ok
      assert [{^id, 1, _since}] = :ets.lookup(LoginThrottle, id)
    end

    test "starts counting again after a login that works", %{user: user} do
      for _round <- 1..2 do
        for _guess <- 1..9, do: Accounts.get_user_by_email_and_password("me@example.com", "wrong")

        assert %User{id: id} =
                 Accounts.get_user_by_email_and_password("me@example.com", @password)

        assert id == user.id
      end
    end

    test "the password is case sensitive" do
      assert Accounts.get_user_by_email_and_password("me@example.com", String.upcase(@password)) ==
               nil
    end

    test "is nil for an unknown email" do
      assert Accounts.get_user_by_email_and_password("you@example.com", @password) == nil
    end

    test "is nil for what is not text" do
      assert Accounts.get_user_by_email_and_password(nil, @password) == nil
      assert Accounts.get_user_by_email_and_password("me@example.com", nil) == nil
      assert Accounts.get_user_by_email_and_password(%{}, [@password]) == nil
      assert Accounts.get_user_by_email_and_password(123, 456) == nil
    end

    test "tells the passwords of two users apart" do
      other = user_fixture(%{email: "other@example.com", password: "the other password"})

      assert Accounts.get_user_by_email_and_password("me@example.com", "the other password") ==
               nil

      assert %User{id: id} =
               Accounts.get_user_by_email_and_password("other@example.com", "the other password")

      assert id == other.id
    end
  end

  describe "get_user/1 and get_user!/1" do
    test "get the user by id" do
      user = user_fixture()

      assert %User{id: id} = Accounts.get_user(user.id)
      assert id == user.id
      assert %User{id: ^id} = Accounts.get_user!(user.id)
    end

    test "get_user/1 is nil and get_user!/1 raises for an unknown id" do
      assert Accounts.get_user(-1) == nil
      assert_raise Ecto.NoResultsError, fn -> Accounts.get_user!(-1) end
    end
  end

  # What mix user.create and the release say when a user cannot be made
  describe "the errors of a user" do
    test "list what is wrong, with the limits filled in" do
      assert {:error, changeset} =
               Accounts.register_user(%{email: "nope", password: "short"})

      assert Ecto.Changeset.traverse_errors(
               changeset,
               &IkeEmailsWeb.CoreComponents.translate_error/1
             ) == %{
               email: ["must have the @ sign and no spaces"],
               password: ["should be at least 12 character(s)"]
             }
    end
  end

  describe "valid_password?/2" do
    test "is false without a user, or without a password to compare" do
      refute User.valid_password?(nil, @password)
      refute User.valid_password?(%User{hashed_password: nil}, @password)
      refute User.valid_password?(%User{hashed_password: "x"}, nil)
    end
  end

  describe "Scope" do
    test "for_user/1 wraps the user, and nothing is no scope" do
      user = user_fixture()

      assert %Scope{user: ^user} = scope = Scope.for_user(user)
      assert Scope.user_id(scope) == user.id
      assert Scope.for_user(nil) == nil
    end

    test "authorize!/2 returns the records of the user and raises for others" do
      user = user_fixture()
      scope = Scope.for_user(user)

      mine = %IkeEmails.Banking.Transaction{user_id: user.id}
      theirs = %IkeEmails.Banking.Transaction{user_id: user.id + 1}

      assert Scope.authorize!(scope, mine) == mine
      assert_raise ArgumentError, fn -> Scope.authorize!(scope, theirs) end
    end
  end
end
