defmodule IkeEmailsWeb.TransactionHistoryLiveTest do
  use IkeEmailsWeb.ConnCase, async: true

  import IkeEmails.Fixtures
  import Phoenix.LiveViewTest

  alias IkeEmails.Banking

  test "requires a session", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/transactions")
  end

  describe "transaction history" do
    setup :register_and_log_in_user

    test "shows all months in compact rows without month-close controls", %{
      conn: conn,
      scope: scope
    } do
      old =
        transaction_fixture(scope, %{
          date: "2025-03-01",
          amount: "20.10",
          sender_details: "A sender"
        })

      new = transaction_fixture(scope, %{amount: "-0.05"})
      other = transaction_fixture(user_scope_fixture())
      {:ok, view, _} = live(conn, ~p"/transactions")
      assert has_element?(view, "#nav-transactions[href='/transactions']")
      assert has_element?(view, "#setup-bank[href='/settings#bank-account']")
      assert has_element?(view, "details#transactions-#{new.id}:first-of-type")
      assert has_element?(view, "#expand-#{old.id}", "+20,10 €")
      assert has_element?(view, "#transactions-#{old.id} dd", "A sender")
      assert has_element?(view, "#reconcile-#{old.id}[href='/?month=2025-03']")
      refute has_element?(view, "#transactions-#{other.id}")
      refute has_element?(view, "#month-nav")
      refute has_element?(view, "#run-month-close")
      refute has_element?(view, "#download-month-report")
      assert has_element?(view, "#money-in", "20,10 €")
      assert has_element?(view, "#money-out", "0,05 €")
      assert has_element?(view, "#net", "+20,05 €")
    end

    test "filters totals and CSV, shows invalid ranges and clears without a navigation", %{
      conn: conn,
      scope: scope
    } do
      transaction_fixture(scope, %{description: "Travel", amount: "-200"})
      transaction_fixture(scope, %{description: "Food", amount: "-10"})
      {:ok, view, _} = live(conn, ~p"/transactions")
      change(view, %{search: "trave", min: "200", sort: "oldest"})
      assert has_element?(view, "#transaction-count", "1 transaction")
      assert has_element?(view, "#net", "-200,00 €")

      assert has_element?(
               view,
               "#export-transactions[method=post][action='/transactions/export'] input[name='filters[search]'][value=trave]"
             )

      assert has_element?(view, "#export-transactions input[name='filters[sort]'][value=oldest]")
      change(view, %{max: "100"})
      assert has_element?(view, "#filter-error")
      assert has_element?(view, "#export-csv[disabled]")
      change(view, %{max: "300", search: "unknown"})
      refute has_element?(view, "#filter-error")
      assert has_element?(view, "#transactions-empty", "No transactions match")
      assert has_element?(view, "#export-csv[disabled]")
      view |> element("#clear-filters") |> render_click()
      assert has_element?(view, "#transaction-count", "2 transactions")
      refute has_element?(view, "#export-csv[disabled]")
      assert has_element?(view, "#net", "-210,00 €")
    end

    test "keeps the filtered page through invoice actions and clamps when it disappears", %{
      conn: conn,
      scope: scope
    } do
      oldest = transaction_fixture(scope, %{date: "2025-01-11", amount: "-1"})
      for _ <- 1..50, do: transaction_fixture(scope, %{amount: "-1"})
      transaction_fixture(scope, %{amount: "30"})
      invoice = invoice_fixture(scope, %{amount_input: "1"})
      {:ok, view, _} = live(conn, ~p"/transactions")
      change(view, %{status: "missing"})
      assert has_element?(view, "#money-out", "51,00 €")
      refute has_element?(view, "#transactions-#{oldest.id}")
      view |> element("#next-page") |> render_click()
      assert has_element?(view, "#page-2[aria-current=page]")
      view |> element("#add-invoice-#{oldest.id}") |> render_click()
      assert_patch(view, ~p"/transactions?attach=#{oldest.id}")
      assert has_element?(view, "#attach-panel #invoice-form")
      view |> element("#attach-panel-close") |> render_click()
      assert_patch(view, ~p"/transactions")
      assert has_element?(view, "#page-2[aria-current=page]")
      view |> element("#add-invoice-#{oldest.id}") |> render_click()
      view |> element("#attach-existing-#{invoice.id}") |> render_click()
      assert_patch(view, ~p"/transactions")
      refute has_element?(view, "#attach-panel")
      refute has_element?(view, "#transaction-pages")
      assert has_element?(view, "#transaction-count", "50 transactions")
      refute has_element?(view, "#transactions-#{oldest.id}")
      change(view, %{status: "invoiced"})

      assert has_element?(
               view,
               "#transactions-#{oldest.id} a[href='/invoices/#{invoice.id}/pdf']"
             )

      view |> element("#detach-#{oldest.id}-#{invoice.id}") |> render_click()
      assert has_element?(view, "#transaction-count", "0 transactions")
      assert [] = Banking.get_transaction!(scope, oldest.id).invoices
    end

    test "marks and clears an exemption and refreshes results on bank completion", %{
      conn: conn,
      scope: scope
    } do
      {:ok, view, _} = live(conn, ~p"/transactions")
      assert has_element?(view, "#transactions-empty", "No transactions yet")
      change(view, %{direction: "out"})
      transaction_fixture(scope, %{amount: "100"})
      row = transaction_fixture(scope)
      send(view.pid, {:bank, :finished})
      assert has_element?(view, "#transaction-count", "1 transaction")
      view |> form("#no-invoice-form-#{row.id}", exempt: %{note: "Tax"}) |> render_submit()

      assert has_element?(
               view,
               "#transactions-#{row.id}[data-status=exempt] #transactions-#{row.id}-note",
               "Tax"
             )

      view |> element("#clear-no-invoice-#{row.id}") |> render_click()
      assert has_element?(view, "#transactions-#{row.id}[data-status=missing]")
    end

    test "uploading from history returns to the filtered list", %{conn: conn, scope: scope} do
      row = transaction_fixture(scope)
      transaction_fixture(scope, %{amount: "200"})
      {:ok, view, _} = live(conn, ~p"/transactions")
      change(view, %{direction: "out"})
      view |> element("#add-invoice-#{row.id}") |> render_click()

      view
      |> file_input("#invoice-form", :pdf, [
        %{name: "new.pdf", content: pdf_fixture(), type: "application/pdf"}
      ])
      |> render_upload("new.pdf")

      view |> form("#invoice-form", invoice: %{issuer_name: "Seller"}) |> render_submit()
      assert_patch(view, ~p"/transactions")
      assert has_element?(view, "#transaction-count", "1 transaction")
      assert has_element?(view, "#transactions-#{row.id}[data-status=invoiced]")
    end
  end

  defp change(view, filters) do
    view |> form("#transaction-filters", filters: filters) |> render_change()
  end
end
