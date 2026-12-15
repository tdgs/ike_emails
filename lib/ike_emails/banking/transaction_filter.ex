defmodule IkeEmails.Banking.TransactionFilter do
  @moduledoc "Validated filters shared by transaction history and its CSV download."

  alias IkeEmails.Money

  defstruct search: "",
            from: nil,
            to: nil,
            direction: "all",
            status: "all",
            min: nil,
            max: nil,
            sort: "newest",
            page: 1

  def parse(params) when is_map(params) do
    with {:ok, search} <- text(params["search"]),
         {:ok, from} <- date(params["from"]),
         {:ok, to} <- date(params["to"]),
         {:ok, min} <- amount(params["min"]),
         {:ok, max} <- amount(params["max"]),
         direction when direction in ~w(all in out) <- Map.get(params, "direction", "all"),
         status when status in ~w(all invoiced exempt missing income) <-
           Map.get(params, "status", "all"),
         sort when sort in ~w(newest oldest highest lowest) <- Map.get(params, "sort", "newest") do
      cond do
        from && to && Date.after?(from, to) ->
          {:error, "The start date must be on or before the end date."}

        min && max && Decimal.gt?(min, max) ->
          {:error, "The minimum amount cannot exceed the maximum."}

        true ->
          {:ok,
           %__MODULE__{
             search: search,
             from: from,
             to: to,
             min: min,
             max: max,
             direction: direction,
             status: status,
             sort: sort
           }}
      end
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, "Choose a valid direction, status and sort order."}
    end
  end

  def parse(_), do: {:error, "Invalid transaction filters."}

  defp text(nil), do: {:ok, ""}

  defp text(value) when is_binary(value) and byte_size(value) <= 1024,
    do: {:ok, String.trim(value)}

  defp text(_), do: {:error, "Use a shorter search term."}

  defp date(value) when value in [nil, ""], do: {:ok, nil}

  defp date(value) do
    with true <- is_binary(value),
         {:ok, date} when date.year > 0 <- Date.from_iso8601(value) do
      {:ok, date}
    else
      _ -> {:error, "Enter a valid date."}
    end
  end

  defp amount(value) when value in [nil, ""], do: {:ok, nil}

  defp amount(value) do
    with true <- is_binary(value) and byte_size(value) <= 40,
         {:ok, cents} <- Money.parse_cents(value) do
      {:ok, Decimal.new(1, cents, -2)}
    else
      _ -> {:error, "Enter amounts without a sign, for example 12,50."}
    end
  end
end
