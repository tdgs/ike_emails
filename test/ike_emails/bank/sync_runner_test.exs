defmodule IkeEmails.Bank.SyncRunnerTest do
  use IkeEmails.DataCase, async: false
  import IkeEmails.Fixtures
  import ExUnit.CaptureLog

  @moduletag :capture_log

  alias IkeEmails.Bank.{SyncRunner, SyncStatus}
  alias IkeEmails.{BankDriverStub, Banking, Settings, Statements, Storage}

  setup :create_user_scope

  setup %{scope: scope} do
    :ok = Settings.set_bank_credentials(scope, bank_attrs(), valid_user_password())
    SyncRunner.subscribe(scope)
    :ok
  end

  defp statements(lines, balance \\ nil) do
    {:ok,
     Jason.encode!(%{
       "Statements" =>
         for(
           {id, date, detail} <- lines,
           do: %{
             "EntryDate" => date,
             "Valeur" => "17/10/2026",
             "Reason" => "SHOP #{id}",
             "Branch" => "99",
             "TransactionUN" => id,
             "Amount" => 10,
             "AmountSign" => "Π",
             "StatementDetails" => detail
           }
         ),
       "PreviousGrossBalance" => 1000,
       "PreviousGrossBalanceSign" => "Π",
       "NewGrossBalance" => balance || 1000 + length(lines) * 10,
       "NewGrossBalanceSign" => "Π"
     })}
  end

  defp script do
    pdf = pdf_fixture()

    %{
      fetch_statements: statements([{"1", "19/10/2026", []}]),
      list_estatements:
        {:ok,
         Jason.encode!(%{
           "EStatements" => [
             %{
               "EStatementIssued" => true,
               "EstatementID" => "1",
               "DateFrom" => "2026-10-01",
               "DateTo" => "2026-10-31",
               "IssuedDate" => "2026-11-02"
             }
           ]
         })},
      fetch_estatement: {:ok, %{bytes: byte_size(pdf), base64: Base.encode64(pdf)}}
    }
  end

  defp run(scope, answers) do
    BankDriverStub.background_script(answers)
    assert :ok = SyncRunner.start(scope, valid_user_password())
    assert_receive {:bank, :started}
    assert_receive {:bank, :finished}, 3000
    status = SyncRunner.status(scope)
    refute status.run_id
    assert status.completed_at
    status.last_result
  end

  test "imports rows and the latest PDF exactly once for their owner", %{scope: scope} do
    other = user_scope_fixture()
    answers = script()

    assert %{"created" => 1, "statement" => "created", "outcome" => "success"} =
             run(scope, answers)

    assert_receive {:driver_call, :fetch_statements, [:iban, 365]}
    assert [row] = Banking.list_transactions_for_month(scope, 2026, 10)
    assert {:ok, _} = Banking.mark_no_invoice(scope, row, "Tax")
    assert %{"existing" => 1, "created" => 0, "statement" => "existing"} = run(scope, answers)
    assert [saved] = Banking.list_transactions_for_month(scope, 2026, 10)
    assert saved.no_invoice
    assert [_] = Statements.list_statements(scope)
    assert [] = Statements.list_statements(other)
    assert [] = Banking.list_transactions_for_month(other, 2026, 10)
    refute SyncRunner.status(other).last_result
  end

  test "incomplete details retain only verified transactions", %{scope: scope} do
    answers = %{
      fetch_statements: statements([{"1", "19/10/2026", []}, {"2", "19/10/2026", []}]),
      fetch_details: BankDriverStub.details(["1"], stopped: 403)
    }

    assert %{"outcome" => "partial", "skipped" => 1, "created" => 1, "error" => "stopped"} =
             run(scope, answers)

    assert [row] = Banking.list_transactions_for_month(scope, 2026, 10)
    assert row.transaction_id == "1"
    refute_receive {:driver_call, :list_estatements, _}
  end

  test "distinguishes no statement, failed download, rejected dates and invalid rows", %{
    scope: scope
  } do
    assert %{"statement" => "unavailable", "outcome" => "success"} =
             run(scope, %{fetch_statements: statements([])})

    answers = %{
      script()
      | fetch_estatement: {:error, :timeout},
        fetch_statements:
          statements([{"1", "31/02/2026", []}, {String.duplicate("x", 256), "19/10/2026", []}])
    }

    assert %{"statement" => "failed", "rejected" => 1, "invalid" => 1, "outcome" => "partial"} =
             run(scope, answers)
  end

  def put(_, _, _), do: {:error, :not_available}

  test "a storage failure preserves new rows", %{scope: scope} do
    config = Application.fetch_env!(:ike_emails, Storage)
    on_exit(fn -> Application.put_env(:ike_emails, Storage, config) end)
    Application.put_env(:ike_emails, Storage, adapter: __MODULE__)

    assert %{"outcome" => "partial", "statement" => "storage_failed", "created" => 1} =
             run(scope, script())

    assert [_] = Banking.list_transactions_for_month(scope, 2026, 10)
  end

  test "requires reauthorization and blocks concurrent edits and starts", %{scope: scope} do
    first = run(scope, %{login: {:error, :bad_credentials}})
    assert first["error"] == "credentials"
    assert {:error, :invalid_password} = SyncRunner.start(scope, "bad")
    test = self()

    BankDriverStub.background_script(%{
      login: fn _ ->
        send(test, {:waiting, self()})

        receive do
          :resume -> {:error, :timeout}
        after
          5000 -> :timeout
        end
      end
    })

    assert :ok = SyncRunner.start(scope, valid_user_password())
    assert_receive {:waiting, pid}, 2000
    assert %SyncStatus{run_id: run_id, last_result: ^first} = SyncRunner.status(scope)
    assert run_id
    assert {:error, :already_running} = SyncRunner.start(scope, valid_user_password())
    assert {:error, :already_running} = Settings.clear_bank_credentials(scope)

    assert {:error, :already_running} =
             Settings.set_bank_credentials(scope, bank_attrs(), valid_user_password())

    send(pid, :resume)
    assert_receive {:bank, :finished}, 2000
    assert SyncRunner.status(scope).last_result["error"] == "timeout"
  end

  test "balance mismatch refuses all writes", %{scope: scope} do
    assert %{"error" => "balance"} =
             run(scope, %{fetch_statements: statements([{"1", "19/10/2026", []}], 2000)})

    assert [] = Banking.list_transactions_for_month(scope, 2026, 10)
  end

  test "crashes and stale run markers are retryable", %{scope: scope} do
    SyncStatus.begin_run(scope.user.id)
    assert SyncRunner.status(scope).last_result["outcome"] == "interrupted"

    assert %{"outcome" => "interrupted"} =
             run(scope, %{login: fn _ -> Process.exit(self(), :kill) end})

    log =
      capture_log(fn ->
        assert %{"outcome" => "interrupted"} =
                 run(scope, %{login: fn _ -> raise "from-the-bank-marker" end})
      end)

    assert log =~ "Bank sync crashed: error RuntimeError"
    refute log =~ "from-the-bank-marker"

    assert %{"outcome" => "success"} = run(scope, script())
  end
end
