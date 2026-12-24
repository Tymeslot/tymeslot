defmodule TymeslotWeb do
  @moduledoc """
  The entrypoint for defining your web interface, such
  as controllers, components, channels, and so on.

  This can be used in your application as:

      use TymeslotWeb, :controller
      use TymeslotWeb, :html

  The definitions below will be executed for every controller,
  component, etc, so keep them short and clean, focused
  on imports, uses and aliases.

  Do NOT define functions inside the quoted expressions
  below. Instead, define additional modules and import
  those modules here.
  """

  # Browser tests only: see `TymeslotWeb.Hooks.TestScopeHook`.
  @test_scope_hook Application.compile_env(:tymeslot, :process_scoped_test_state, false)

  # favicon.ico sits at the root rather than being linked from <head>. Chrome
  # downloads a linked .ico on every page load even alongside an SVG icon it
  # prefers, and even when the link carries `type`; served from the well-known
  # root path it is requested only by the browsers that actually need it —
  # those without SVG favicon support, which look there by default.
  @spec static_paths() :: [String.t()]
  def static_paths, do: ~w(assets css fonts icons images uploads videos embed.js favicon.ico)

  @spec router() :: Macro.t()
  # The router macro is a declarative list of HTTP/LiveView pipelines; ABC
  # complexity counts each `plug` as a branch, which overstates the real
  # cognitive complexity. Suppress here rather than fracture the macro with
  # indirection purely to satisfy the metric.
  # credo:disable-for-next-line Credo.Check.Refactor.ABCSize
  def router do
    quote do
      use Phoenix.Router, helpers: false

      # Import common connection and controller functions to use in pipelines
      import Plug.Conn
      # `plug :protect_from_forgery` resolves to ForgeryProtection's version:
      # the same CSRF check, but a stale token sends the visitor back to try
      # again instead of raising a 403.
      import Phoenix.Controller, except: [protect_from_forgery: 1, protect_from_forgery: 2]
      import Phoenix.LiveView.Router
      import TymeslotWeb.Plugs.ForgeryProtection, only: [protect_from_forgery: 2]

      # =============================================================================
      # Shared Pipelines
      # =============================================================================

      pipeline :browser do
        plug :accepts, ["html"]
        plug :fetch_session
        plug :fetch_live_flash
        plug :put_root_layout, html: {TymeslotWeb.Layouts, :root}
        plug :put_secure_browser_headers
        plug TymeslotWeb.Plugs.SecurityHeadersPlug
        plug TymeslotWeb.Plugs.FetchCurrentUser
        plug TymeslotWeb.Plugs.SetLoggerMetadata
        plug TymeslotWeb.Plugs.LocalePlug, prefer_user_locale: true, surface: :admin
        # After LocalePlug, so a stale token's retry flash is in the visitor's
        # language. The plugs above only read the session or tidy it.
        plug :protect_from_forgery
        plug TymeslotWeb.Plugs.RecordDetectedLocalePlug
      end

      # The token pages a guest opens from a link: one in an email (booking
      # verification, guest responses, seat cancel and reschedule) or a host's
      # personal invitation to book. Identical to `:browser` but for the
      # locale: it resolves on the booking surface, so a guest can read them in
      # a booking-only language, and ignores the signed-in user's interface
      # language, which belongs to whoever is logged in rather than to the
      # guest.
      pipeline :guest_browser do
        plug :accepts, ["html"]
        plug :fetch_session
        plug :fetch_live_flash
        plug :put_root_layout, html: {TymeslotWeb.Layouts, :root}
        plug :put_secure_browser_headers
        plug TymeslotWeb.Plugs.SecurityHeadersPlug
        plug TymeslotWeb.Plugs.FetchCurrentUser
        plug TymeslotWeb.Plugs.SetLoggerMetadata
        plug TymeslotWeb.Plugs.LocalePlug, surface: :booking
        # After LocalePlug, as in :browser.
        plug :protect_from_forgery
      end

      # Placed ahead of a browser pipeline, so that a page that does not exist
      # answers 404 rather than 406 to a client not asking for HTML.
      pipeline :missing_page do
        plug TymeslotWeb.Plugs.MissingPageFormatPlug, missing: :always
      end

      pipeline :maybe_missing_organiser do
        plug TymeslotWeb.Plugs.MissingPageFormatPlug, missing: :unknown_username
      end

      pipeline :theme_browser do
        plug TymeslotWeb.Plugs.RejectStaticPathsPlug
        plug :accepts, ["html"]
        plug :fetch_session
        plug :fetch_live_flash
        plug :put_root_layout, html: {TymeslotWeb.Layouts, :scheduling_root}
        plug :put_secure_browser_headers
        plug TymeslotWeb.Plugs.SecurityHeadersPlug, allow_embedding: true
        plug TymeslotWeb.Plugs.EmbedTokenPlug
        plug TymeslotWeb.Plugs.FetchCurrentUser
        plug TymeslotWeb.Plugs.SetLoggerMetadata
        plug TymeslotWeb.Plugs.LocalePlug, surface: :booking
        # After LocalePlug, as in :browser.
        plug :protect_from_forgery
        plug TymeslotWeb.Plugs.ThemeProtectionPlug
      end

      # Minimal pipeline for the public, content-free embed-unavailable notice.
      # SecurityHeadersPlug runs in `:any` mode so the page frames on ANY
      # origin (including ones embedding is blocked on) — that's the whole
      # point: it replaces the marketing-homepage fallback inside the iframe.
      # No session: the notice is framed cross-site, where the browser withholds
      # the SameSite=Lax session cookie, so the locale comes from the `locale`
      # query param EmbedAuthHook forwards from the refused booking page, then
      # Accept-Language.
      pipeline :embed_notice do
        plug :accepts, ["html"]
        plug :put_secure_browser_headers
        plug TymeslotWeb.Plugs.SecurityHeadersPlug, allow_embedding: :any
        plug TymeslotWeb.Plugs.LocalePlug, surface: :booking, session: false
      end

      pipeline :api do
        plug :accepts, ["json"]
        plug TymeslotWeb.Plugs.SecurityHeadersPlug
        plug TymeslotWeb.Plugs.SetLoggerMetadata
      end

      # Calendar providers (Microsoft Graph, Google) confirm a new push
      # subscription with a synchronous validation handshake: they call the
      # notification URL and negotiate for `text/plain`, expecting the challenge
      # token echoed back verbatim. The json-only `:api` pipeline rejects that
      # request with `406 Not Acceptable`, so the provider abandons the
      # subscription with an `HTTP 400` validation error. Accepting `text/plain`
      # alongside `json` lets the handshake through to the controller.
      pipeline :calendar_webhook do
        plug :accepts, ["json", "txt"]
        plug TymeslotWeb.Plugs.SecurityHeadersPlug
        plug TymeslotWeb.Plugs.SetLoggerMetadata
      end

      pipeline :webhook do
        plug TymeslotWeb.Plugs.StripeWebhookPlug
        plug :accepts, ["json"]
        plug TymeslotWeb.Plugs.SetLoggerMetadata
      end

      # Public, unauthenticated iCalendar feed (free/busy). Calendar clients
      # subscribe with `Accept: text/calendar` (the `ics` format) or `*/*`, so
      # the json-only `:api` pipeline would `406` them.
      pipeline :public_feed do
        plug :accepts, ["ics", "txt", "json"]
        plug TymeslotWeb.Plugs.SecurityHeadersPlug
        plug TymeslotWeb.Plugs.SetLoggerMetadata
      end

      # Public, unauthenticated redirects a browser follows from a page or an
      # email: no session and no layout; a controller that cannot redirect
      # sets its own layout for the page it answers with instead.
      pipeline :public_redirect do
        plug :accepts, ["html"]
        plug TymeslotWeb.Plugs.SecurityHeadersPlug
        plug TymeslotWeb.Plugs.SetLoggerMetadata
      end

      pipeline :require_authenticated_user do
        plug TymeslotWeb.Plugs.RequireAuthPlug
      end
    end
  end

  @spec controller() :: Macro.t()
  def controller do
    quote do
      use Phoenix.Controller,
        formats: [:html, :json],
        layouts: [html: TymeslotWeb.Layouts]

      import Plug.Conn

      unquote(verified_routes())
    end
  end

  @spec live_view() :: Macro.t()
  def live_view do
    quote do
      use Phoenix.LiveView,
        layout: {TymeslotWeb.Layouts, :app}

      unquote(test_scope_hook())
      on_mount TymeslotWeb.Hooks.LoggerMetadataHook

      unquote(html_helpers())
    end
  end

  defp test_scope_hook do
    if @test_scope_hook, do: quote(do: on_mount(TymeslotWeb.Hooks.TestScopeHook))
  end

  @spec live_component() :: Macro.t()
  def live_component do
    quote do
      use Phoenix.LiveComponent

      unquote(html_helpers())
    end
  end

  @spec html() :: Macro.t()
  def html do
    quote do
      use Phoenix.Component

      # Import convenience functions from controllers
      import Phoenix.Controller,
        only: [get_csrf_token: 0, view_module: 1, view_template: 1]

      # Include general helpers for rendering HTML
      unquote(html_helpers())
    end
  end

  defp html_helpers do
    quote do
      # HTML escaping functionality
      import Phoenix.HTML
      # Core UI components
      use TymeslotWeb.Components.CoreComponents
      import TymeslotWeb.StepNavigation

      # Shortcut for generating JS commands
      alias Phoenix.LiveView.JS

      # Shared helpers
      alias TymeslotWeb.Hooks.ModalHook
      alias TymeslotWeb.Live.Dashboard.Shared.DashboardHelpers
      alias TymeslotWeb.Live.Shared.Flash

      # Routes generation with the ~p sigil
      unquote(verified_routes())
    end
  end

  @spec verified_routes() :: Macro.t()
  def verified_routes do
    quote do
      use Phoenix.VerifiedRoutes,
        endpoint: TymeslotWeb.Endpoint,
        router: TymeslotWeb.Router,
        statics: TymeslotWeb.static_paths()
    end
  end

  @doc """
  When used, dispatch to the appropriate controller/live_view/etc.
  """
  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end
end
