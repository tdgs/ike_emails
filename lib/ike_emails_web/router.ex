defmodule IkeEmailsWeb.Router do
  use IkeEmailsWeb, :router

  import IkeEmailsWeb.UserAuth

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {IkeEmailsWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_current_scope_for_user
  end

  pipeline :oauth do
    plug AttestoPhoenix.Plug.PutConfig, otp_app: :ike_emails
  end

  pipeline :oauth_browser do
    plug AttestoPhoenix.Interaction.BrowserBinding
  end

  scope "/", AttestoPhoenix.Controller do
    pipe_through :oauth
    get "/.well-known/oauth-authorization-server", DiscoveryController, :show
    get "/.well-known/jwks.json", JWKSController, :show
    post "/oauth/register", RegistrationController, :create
    post "/oauth/token", TokenController, :create
    post "/oauth/revoke", RevocationController, :create
  end

  scope "/oauth" do
    pipe_through [:browser, :require_authenticated_user, :oauth_browser, :oauth]
    get "/authorize", AttestoPhoenix.Controller.AuthorizeController, :authorize
    get "/consent", IkeEmailsWeb.ConsentController, :show
    post "/consent", IkeEmailsWeb.ConsentController, :create
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :api_auth do
    plug IkeEmailsWeb.Plugs.ApiAuth
  end

  scope "/", IkeEmailsWeb do
    pipe_through [:browser, :redirect_if_authenticated]

    get "/login", SessionController, :new
  end

  defp private_page(conn, _opts) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("referrer-policy", "strict-origin")
  end

  scope "/admin", IkeEmailsWeb do
    pipe_through [:browser, :private_page, :require_authenticated_user, :require_admin]

    get "/", AdminController, :new
    post "/users", AdminController, :create
    post "/users/:id/admin", AdminController, :set_admin
  end

  scope "/", IkeEmailsWeb do
    pipe_through [:browser, :private_page]

    get "/setup", SetupController, :new
    post "/setup/preview", SetupController, :preview
    post "/setup", SetupController, :create
  end

  scope "/", IkeEmailsWeb do
    pipe_through :browser

    post "/login", SessionController, :create
    delete "/logout", SessionController, :delete
  end

  scope "/", IkeEmailsWeb do
    pipe_through [:browser, :require_authenticated_user]

    live_session :require_authenticated_user,
      on_mount: [{IkeEmailsWeb.UserAuth, :require_authenticated}] do
      live "/", ReconciliationLive, :index
      live "/transactions", ReconciliationLive, :transactions
      live "/transactions/:id/invoice", ReconciliationLive, :attach

      live "/invoices", InvoiceLive.Index, :index
      live "/invoices/drafts/:id", InvoiceLive.Index, :draft
      live "/invoices/new", InvoiceLive.Index, :new
      live "/invoices/:id/edit", InvoiceLive.Index, :edit

      live "/statements", StatementLive.Index, :index

      live "/settings", SettingsLive.Index, :index
    end

    post "/transactions/export", TransactionExportController, :create
    get "/invoices/drafts/:id/pdf", InvoicePdfController, :draft
    get "/invoices/:id/pdf", InvoicePdfController, :show
    get "/statements/:id/pdf", StatementPdfController, :show
    get "/reports/:month", MonthReportController, :show
  end

  # The bank crawler logs in with the email and password of a user, and pushes
  # that user's transactions with the token it gets
  scope "/api", IkeEmailsWeb do
    pipe_through :api

    post "/auth/token", ApiTokenController, :create
  end

  scope "/api", IkeEmailsWeb do
    pipe_through [:api, :api_auth]

    post "/transactions", TransactionController, :create
    put "/statements/:month", StatementController, :create
  end

  # Enable LiveDashboard in development
  if Application.compile_env(:ike_emails, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: IkeEmailsWeb.Telemetry
    end
  end
end
