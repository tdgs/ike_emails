defmodule IkeEmailsWeb.TransactionExportControllerTest do
  use IkeEmailsWeb.ConnCase, async: true

  import IkeEmails.Fixtures
  alias IkeEmails.Bank.Csv

  test "requires a session", %{conn: conn} do
    assert redirected_to(post(conn, ~p"/transactions/export", filters: %{sort: "newest"})) ==
             ~p"/login"
  end

  describe "download" do
    setup :register_and_log_in_user

    test "exports all filtered pages, sorted and scoped, with only crawler fields", %{
      conn: conn,
      scope: scope
    } do
      transaction_fixture(scope, %{
        description: "Coffee, \"Tea\"\r\nΑθήνα",
        amount: "-0.50",
        transaction_id: "001",
        date: "2025-12-30",
        value_date: "2026-01-02",
        sender_details: "Seller"
      })

      for _ <- 1..50, do: transaction_fixture(scope, %{description: "Coffee", amount: "3.00"})
      transaction_fixture(scope, %{description: "Not included"})
      transaction_fixture(user_scope_fixture(), %{description: "Coffee"})

      conn =
        post(conn, ~p"/transactions/export",
          filters: %{search: "coffee", sort: "oldest", page: "2"}
        )

      assert [disposition] = get_resp_header(conn, "content-disposition")
      assert disposition == ~s(attachment; filename="transactions-#{Date.utc_today()}.csv")
      assert response_content_type(conn, :csv) =~ "text/csv"
      assert {:ok, [header, first | more]} = Csv.parse(response(conn, 200))

      assert header ==
               ~w(date value_date description branch transaction_id amount conversion_details sender_details additional_information)

      assert first == [
               "2025-12-30",
               "2026-01-02",
               "Coffee, \"Tea\"\r\nΑθήνα",
               "99",
               "001",
               "-0.50",
               "",
               "Seller",
               ""
             ]

      assert length(more) == 50
      assert Enum.all?(more, &match?([_, _, "Coffee", _, _, "3.00", _, _, _], &1))
    end

    test "rejects invalid filters instead of downloading all rows", %{conn: conn} do
      assert response(post(conn, ~p"/transactions/export", filters: %{from: "bad"}), 400)
      assert response(post(conn, ~p"/transactions/export", %{}), 400)
    end
  end
end
