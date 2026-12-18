defmodule IkeEmails.SentryCollector do
  @moduledoc "Intercepts MCP issues before the SDK checks for a DSN."

  def capture(%Sentry.Event{source: :mcp} = event) do
    if pid = Process.whereis(__MODULE__), do: send(pid, {:mcp_issue, event})
    nil
  end

  def capture(other), do: other
end
