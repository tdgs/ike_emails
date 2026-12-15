defmodule IkeEmailsWeb.BankSyncLiveTest do
  use IkeEmailsWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import IkeEmails.Fixtures
  import ExUnit.CaptureLog

  @moduletag :capture_log

  alias IkeEmails.Bank.SyncRunner
  alias IkeEmails.{BankDriverStub, Banking, Settings}

  setup :register_and_log_in_user

  test "Phoenix filters the bank login as parsed fields and as an encoded submission" do
    params = Map.put(bank_attrs(), "password", valid_user_password())

    assert Enum.all?(Phoenix.Logger.filter_values(params), fn {_, value} ->
             value == "[FILTERED]"
           end)

    assert Phoenix.Logger.filter_values(%{"value" => URI.encode_query(params)})["value"] ==
             "[FILTERED]"
  end

  defp save(view, attrs) do
    view |> form("#bank-credentials-form", attrs) |> render_submit()
  end

  defp sync(view, password) do
    view |> form("#bank-sync-form", %{"password" => password}) |> render_submit()
  end

  defp wait_for(view, selector, tries \\ 100) do
    cond do
      has_element?(view, selector) -> :ok
      tries == 0 -> flunk("Missing #{selector}")
      true -> Process.sleep(10) && wait_for(view, selector, tries - 1)
    end
  end

  test "setup, replacement and removal update both pages without retaining submitted secrets", %{
    conn: conn,
    scope: scope
  } do
    {:ok, home, _} = live(conn, ~p"/")
    assert has_element?(home, "#setup-bank[href='/settings#bank-account']")
    {:ok, settings, _} = live(conn, ~p"/settings")
    refute has_element?(settings, "#bank-credentials-form[phx-change]")
    attrs = Map.put(bank_attrs(), "password", valid_user_password())

    logs =
      capture_log(fn ->
        save(settings, %{attrs | "password" => "invalid-password-marker"})
        assert has_element?(settings, "#bank-save-error")
        refute Settings.bank_configured?(scope)
        save(settings, attrs)
        assert has_element?(settings, "#sync-bank")
        refute has_element?(settings, "#bank-credentials-form")
        wait_for(home, "#sync-bank")
      end)

    for value <- ["invalid-password-marker" | Map.values(attrs)] do
      refute logs =~ value
      refute inspect(:sys.get_state(settings.pid).socket.assigns, limit: :infinity) =~ value
    end

    settings |> element("#replace-bank") |> render_click()
    assert has_element?(settings, "#bank-credentials-form")
    save(settings, %{attrs | "bank_username" => "new-user"})
    assert {:ok, credentials} = Settings.unseal_bank_credentials(scope, valid_user_password())
    assert IkeEmails.Chrome.Secret.reveal(credentials.username) == "new-user"
    settings |> element("#remove-bank[data-confirm]") |> render_click()
    refute Settings.bank_configured?(scope)
    wait_for(home, "#setup-bank")
  end

  test "sync requires the app password each time and sanitizes login failures", %{
    conn: conn,
    scope: scope
  } do
    :ok = Settings.set_bank_credentials(scope, bank_attrs(), valid_user_password())
    BankDriverStub.background_script(%{login: {:error, :bad_credentials}})
    {:ok, view, _} = live(conn, ~p"/")
    view |> element("#sync-bank") |> render_click()
    assert has_element?(view, "#bank-sync-dialog")
    sync(view, "invalid")
    assert has_element?(view, "#bank-sync-error")
    refute_received {:driver_call, _, _}
    sync(view, valid_user_password())
    wait_for(view, "#bank-sync-result[data-outcome=failed]")
    refute has_element?(view, "#bank-sync-dialog")
    view |> element("#sync-bank") |> render_click()
    assert has_element?(view, "#sync-password")
    view |> element("#cancel-bank-sync") |> render_click()
    refute has_element?(view, "#bank-sync-dialog")
    assert_received {:driver_call, :login, _}
    refute_received {:driver_call, :login, _}
  end

  test "history starts a sync and displays its result without clearing filters", %{
    conn: conn,
    scope: scope
  } do
    :ok = Settings.set_bank_credentials(scope, bank_attrs(), valid_user_password())

    BankDriverStub.background_script(%{
      fetch_statements:
        {:ok,
         Jason.encode!(%{
           "Statements" => [],
           "PreviousGrossBalance" => 0,
           "PreviousGrossBalanceSign" => "Π",
           "NewGrossBalance" => 0,
           "NewGrossBalanceSign" => "Π"
         })}
    })

    transaction_fixture(scope)
    {:ok, view, _} = live(conn, ~p"/transactions")
    view |> form("#transaction-filters", filters: %{direction: "in"}) |> render_change()
    view |> element("#sync-bank") |> render_click()
    sync(view, valid_user_password())
    wait_for(view, "#bank-sync-result[data-outcome=success]")
    assert has_element?(view, "#transaction-count", "0 transactions")
  end

  test "a sync from settings survives navigation, refreshes the selected month and shows the result on reconnect",
       %{conn: conn, scope: scope} do
    :ok = Settings.set_bank_credentials(scope, bank_attrs(), valid_user_password())
    :ok = SyncRunner.subscribe(scope)
    test = self()

    BankDriverStub.background_script(%{
      fetch_statements: fn _ ->
        send(test, {:working, self()})

        receive do
          :resume ->
            {:ok,
             Jason.encode!(%{
               "Statements" => [
                 %{
                   "EntryDate" => "14/10/2026",
                   "Valeur" => "14/10/2026",
                   "Reason" => "COFFEE",
                   "TransactionUN" => "one",
                   "Branch" => "99",
                   "Amount" => 10,
                   "AmountSign" => "Π"
                 }
               ],
               "PreviousGrossBalance" => 1000,
               "PreviousGrossBalanceSign" => "Π",
               "NewGrossBalance" => 1010,
               "NewGrossBalanceSign" => "Π"
             })}
        after
          5000 -> {:error, :timeout}
        end
      end
    })

    {:ok, view, _} = live(conn, ~p"/settings")
    {:ok, home, _} = live(conn, ~p"/?month=2026-10")
    view |> element("#sync-bank") |> render_click()
    sync(view, valid_user_password())
    assert_receive {:working, worker}, 2000
    assert has_element?(view, "#remove-bank[disabled]")
    wait_for(home, "#sync-bank[disabled]")
    GenServer.stop(view.pid)
    {:ok, reopened, _} = live(conn, ~p"/settings")
    assert has_element?(reopened, "#bank-sync-running")
    send(worker, :resume)
    assert_receive {:bank, :finished}, 2000
    [row] = Banking.list_transactions_for_month(scope, 2026, 10)
    wait_for(home, "#transactions-#{row.id}")
    wait_for(reopened, "#bank-sync-result[data-outcome=success]")
    refute has_element?(reopened, "#sync-bank[disabled]")
    {:ok, fresh, _} = live(conn, ~p"/")
    assert has_element?(fresh, "#bank-sync-result[data-outcome=success]")
  end
end
