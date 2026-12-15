defmodule IkeEmails.TransactionHistoryTest do
  use IkeEmails.DataCase, async: true

  import IkeEmails.Fixtures

  alias IkeEmails.Banking
  alias IkeEmails.Banking.TransactionFilter

  setup do
    %{scope: user_scope_fixture()}
  end

  defp history(scope, params) do
    {:ok, filters} = TransactionFilter.parse(params)
    Banking.paginate_transactions(scope, filters)
  end

  test "counts a payment once regardless of invoice count and mirrors reconciliation status", %{
    scope: scope
  } do
    payment = transaction_fixture(scope, %{amount: "-10.12"})
    invoice_fixture(scope, %{}, transaction_ids: [payment.id])
    invoice_fixture(scope, %{}, transaction_ids: [payment.id])
    fee = transaction_fixture(scope, %{amount: "-0.01"})
    {:ok, _} = Banking.mark_no_invoice(scope, fee)
    missing = transaction_fixture(scope, %{amount: "-1"})
    income = transaction_fixture(scope, %{amount: "30"})
    transaction_fixture(user_scope_fixture(), %{amount: "1000"})

    assert history(scope, %{}).totals == %{count: 4, incoming: 3000, outgoing: 1113, net: 1887}

    for {status, row} <- [invoiced: payment, exempt: fee, missing: missing, income: income] do
      result = history(scope, %{"status" => Atom.to_string(status)})
      assert [match] = result.transactions
      assert match.id == row.id
      assert Banking.status(match) == status
      assert result.totals.count == 1
    end

    assert history(scope, %{"direction" => "out"}).totals.net == -1113
    assert history(scope, %{"direction" => "in"}).totals.incoming == 3000
  end

  test "search is literal and case insensitive and combines with inclusive booking dates and absolute amounts",
       %{scope: scope} do
    row =
      transaction_fixture(scope, %{
        description: "ACME 10%_off",
        amount: "-1234.56",
        transaction_id: "PAY-33",
        sender_details: "ΑΘΗΝΑΣ",
        additional_information: "Memo",
        value_date: "2026-10-13"
      })

    transaction_fixture(scope, %{description: "ACME 10X_off", amount: "-1234.56"})
    transaction_fixture(scope, %{description: "ACME 10%_off", amount: "-1234.55"})

    transaction_fixture(scope, %{
      description: "ACME 10%_off",
      amount: "-1234.56",
      date: "2026-10-11"
    })

    transaction_fixture(scope, %{description: "ACME 10%_off", amount: "1234.56"})

    for term <- ["acme 10%_", "pay-33", "αθηνας", "mEMO"] do
      params = %{
        "search" => term,
        "from" => "2026-10-12",
        "to" => "2026-10-12",
        "min" => "1.234,56",
        "max" => "1234.56",
        "direction" => "out"
      }

      result = history(scope, params)
      assert Enum.map(result.transactions, & &1.id) == [row.id], term
      assert result.totals.net == -123_456
    end
  end

  test "orders by signed amount, breaks ties deterministically and clamps pages", %{scope: scope} do
    a = transaction_fixture(scope, %{amount: "15.00", date: "2025-01-01"})
    b = transaction_fixture(scope, %{amount: "-5.00"})
    c = transaction_fixture(scope, %{amount: "-5.00"})

    for {sort, expected} <- [
          {"newest", [c, b, a]},
          {"oldest", [a, b, c]},
          {"highest", [a, c, b]},
          {"lowest", [b, c, a]}
        ] do
      assert Enum.map(history(scope, %{"sort" => sort}).transactions, & &1.id) ==
               Enum.map(expected, & &1.id)
    end

    assert Banking.paginate_transactions(scope, %TransactionFilter{page: 22}).page == 1
  end

  test "invalid ranges and malformed options fail validation" do
    for params <- [
          %{"min" => "100", "max" => "3"},
          %{"min" => "-1"},
          %{"from" => "2026-02-29"},
          %{"from" => "2026-01-01", "to" => "2025-01-01"},
          %{"status" => "no"},
          %{"sort" => "bogus"},
          %{"search" => []},
          %{"direction" => "asc"}
        ] do
      assert {:error, _} = TransactionFilter.parse(params)
    end
  end
end
