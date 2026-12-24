defmodule TymeslotWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :tymeslot

  # Records exceptions raised outside the router: in an endpoint plug, or in a
  # router pipeline plug, which Phoenix runs before its `router_dispatch`
  # telemetry span (so ErrorTracker's Phoenix integration never sees them).
  # An error the router integration has already recorded is not recorded
  # again: both report through one function that marks the process once it
  # has reported.
  use ErrorTracker.Integrations.Plug

  alias Plug.Static
  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.StaticCompressors
  alias Tymeslot.Media.Uploads
  alias TymeslotWeb.Helpers.ClientIP
  alias TymeslotWeb.Plugs.RejectBannedSourcePlug
  alias TymeslotWeb.Plugs.RejectScannerProbesPlug

  # The session will be stored in the cookie and signed,
  # this means its contents can be read but not tampered with.
  # Set :encryption_salt if you would also like to encrypt it.
  #
  # No `:secure` here: `SessionPlug` sets it from the configured URL scheme at
  # request time. Only writing a cookie reads it, so the LiveView socket, which
  # only reads the session, takes these options as they are.
  @session_options [
    store: :cookie,
    key: "_tymeslot_key",
    # Use a stable, non-secret salt. secret_key_base is the actual secret.
    signing_salt:
      Application.compile_env(:tymeslot, [TymeslotWeb.Endpoint, :session_signing_salt]),
    # Lax is required so the session cookie accompanies OAuth callbacks.
    same_site: "Lax",
    http_only: true
  ]

  # Only the wire protocol the LiveView JavaScript client speaks, which it
  # always names (`vsn=2.0.0`). Phoenix would also accept 1.0.0, and assumes
  # it when a client names no version: a hand-built client that copies a join
  # frame but drops the query string would get the 1.0.0 serializer and crash
  # its socket on the first frame. Limited to 2.0.0, it is refused at connect.
  @socket_serializers [{Phoenix.Socket.V2.JSONSerializer, "~> 2.0.0"}]

  # The most a client may send in one WebSocket frame, in bytes. The largest
  # frames a page sends are forms: every change sends the whole form,
  # URL-encoded, so a full 2,000-character answer takes up to 24 KB (an emoji is
  # 12 bytes) and this leaves room for forty of them. Upload chunks are 64 KB.
  # A form over the limit cannot recover: the client reconnects and sends it
  # again, so keep this far above what a form can hold.
  #
  # Bandit holds a message split over several frames to the same size, which
  # only its own option can set, so the number lives there.
  #
  # Neither limit reaches long polling, whose requests may carry 8 MB, so the
  # sockets offer WebSocket alone. It is all the JavaScript client uses: it is
  # given no long polling fallback.
  @max_frame_size Application.compile_env!(:tymeslot, [
                    TymeslotWeb.Endpoint,
                    :http,
                    :websocket_options,
                    :max_fragmented_message_size
                  ])

  socket "/live", TymeslotWeb.LiveSocket,
    websocket: [
      connect_info: [
        # The page a mount asked for, so a sign-in it is sent to can end there.
        :uri,
        :peer_data,
        :x_headers,
        :user_agent,
        session: @session_options
      ],
      # 60 seconds keepalive timeout
      timeout: 60_000,
      max_frame_size: @max_frame_size,
      # Reduce noise from disconnection logs
      transport_log: false,
      serializer: @socket_serializers
    ]

  # Embed socket — no session cookie verification so cross-site iframes
  # work on mobile browsers that block third-party SameSite=Lax cookies.
  # Auth is handled by signed embed tokens in the LiveView session instead.
  socket "/embed-live", TymeslotWeb.LiveSocket,
    websocket: [
      connect_info: [
        :peer_data,
        :x_headers,
        :user_agent
      ],
      timeout: 60_000,
      max_frame_size: @max_frame_size,
      transport_log: false,
      serializer: @socket_serializers
    ]

  # Lets browser tests share the test's Ecto sandbox connection
  if Application.compile_env(:tymeslot, :environment) == :test do
    plug Phoenix.Ecto.SQL.Sandbox
  end

  # Serve at "/" the static files from "priv/static" directory.
  #
  # You should set gzip to true if you are running phx.digest
  # when deploying your static files in production.
  plug :serve_robots

  @unversioned_cache_control (case Application.compile_env(:tymeslot, :environment) do
                                :dev -> "public"
                                _env -> "public, max-age=3600, must-revalidate"
                              end)

  # Precompiled `*.zst` and `*.gz` siblings (written by `mix phx.digest`) are
  # served in preference to the plain asset, best-first. The list is empty
  # outside production, where the watchers rebuild the plain file but never its
  # siblings and a stale one would be served instead of fresh CSS.
  plug Plug.Static,
    at: "/",
    from: :tymeslot,
    encodings: StaticCompressors.encodings(Application.compile_env(:tymeslot, :environment)),
    # Files requested without a `?vsn=` fingerprint (esbuild's code-split
    # chunks, and anything referenced by a literal path) otherwise answer with
    # a bare `public`, which browsers treat as "revalidate every time". An
    # hour of freshness plus the ETag revalidation Plug.Static already sends
    # keeps them out of the critical path on repeat visits without risking a
    # stale asset for long. Development keeps the bare `public`: nothing is
    # digested there, so every asset is unfingerprinted and an hour of
    # freshness would let a reload run yesterday's CSS and JS against a fresh
    # build.
    cache_control_for_etags: @unversioned_cache_control,
    only: TymeslotWeb.static_paths() ++ ["embed.js"],
    # embed.js is a standalone file at the root (not under /assets/).
    # `only` handles the canonical /embed.js path.
    # `only_matching: ["embed-"]` covers digested /embed-<hash>.js variants
    # without over-matching unrelated paths like /embeddings/... or /embed-anything.
    only_matching: ["embed-"]

  # Static sources contributed by external layers via the
  # :extra_static_sources config key. Empty by default — see the plug.
  plug TymeslotWeb.Plugs.ExtraStatic

  defp serve_robots(%{request_path: "/robots.txt"} = conn, _opts) do
    {app, file} =
      case AppEnv.get_env(:tymeslot, :robots_file, "robots.core.txt") do
        {app, file} when is_atom(app) and is_binary(file) -> {app, file}
        file when is_binary(file) -> {:tymeslot, file}
      end

    conn
    |> put_resp_content_type("text/plain")
    |> send_file(200, Path.join(:code.priv_dir(app), "static/#{file}"))
    |> halt()
  end

  defp serve_robots(conn, _opts), do: conn

  # Serve uploaded files from the data directory.
  # `UploadStaticSecurity` gates the mount to an extension allowlist and
  # sets `X-Content-Type-Options: nosniff` so a stray `evil.html` written
  # under the upload root can never be served as same-origin HTML.
  plug TymeslotWeb.Plugs.UploadStaticSecurity

  # Resolved at runtime rather than through `compile_env`. The upload root is
  # the one endpoint setting the test suite varies per run: `config/test.exs`
  # suffixes it per test partition so partitioned suites cannot write
  # over each other. Pinned at compile time, that suffix makes every partition
  # but the one the build was compiled for abort at boot on a compile-env
  # mismatch, which rules out `mix test --partitions` entirely.
  #
  # `Plug.Static.init/1` is therefore called on first use instead of at compile
  # time, and its result cached in `:persistent_term` so the cost is paid once
  # per node rather than per request.
  plug :serve_uploads

  @upload_static_key {__MODULE__, :upload_static_opts}

  defp serve_uploads(conn, _opts) do
    Static.call(conn, upload_static_opts())
  end

  defp upload_static_opts do
    case :persistent_term.get(@upload_static_key, nil) do
      nil ->
        opts =
          Static.init(
            at: "/uploads",
            from: Uploads.root(),
            gzip: false
          )

        :persistent_term.put(@upload_static_key, opts)
        opts

      opts ->
        opts
    end
  end

  # Code reloading can be explicitly enabled under the
  # :code_reloader configuration of your endpoint.
  if code_reloading? do
    # `:phoenix_live_reload` is declared `only: :dev`, and Mix discards a
    # dependency's dev-only dependencies, so the module is invisible while this
    # endpoint is compiled from inside a parent application's build. It is
    # still present at boot there, supplied by that application's own dev
    # dependency, and `:plug_init_mode` is `:runtime` in dev, so the plug
    # resolves fine. Only the compiler cannot see it, hence the suppression
    # rather than a `Code.ensure_loaded?/1` guard, which would silently compile
    # live reloading out of every such build.
    @compile {:no_warn_undefined, Phoenix.LiveReloader}

    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    plug Phoenix.CodeReloader
  end

  plug Plug.RequestId
  plug TymeslotWeb.Plugs.CorrelationId

  # The router's pipelines set the user. Clearing the last request's here keeps
  # it off a request that is answered before it gets to one: a redirect, a 404,
  # a refused body. Behind a proxy that request may well be another visitor's.
  plug TymeslotWeb.Plugs.SetLoggerMetadata

  # Derive client IP from proxy headers, on a connection from a loopback,
  # private or trusted proxy peer only (see `TrustedRemoteIpPlug`). The options
  # are `RemoteIp`'s, which reads no application config, so they belong here.
  # `headers:` narrows its default list to the two the socket path reads:
  # `forwarded` and `x-client-ip` would let a client that a proxy does not strip
  # them from name its own rate-limit key. `clients:` and `proxies:` are MFAs so
  # the `:trust_private_client_ips` flag and the `:trusted_proxies` ranges are
  # read at runtime.
  plug TymeslotWeb.Plugs.TrustedRemoteIpPlug,
    headers: ~w[x-forwarded-for x-real-ip],
    clients: {__MODULE__, :remote_ip_clients, []},
    proxies: {__MODULE__, :remote_ip_proxies, []}

  # After RemoteIp, so a ban is enforced on the client's own address, not on
  # its proxy's.
  plug RejectBannedSourcePlug

  # After RemoteIp, so a probe is logged under the client's own address. Before
  # telemetry, which would write a request log line per probe, and before
  # the trailing-slash redirect, which would answer `/wp-admin/` with a 301.
  plug RejectScannerProbesPlug

  # `log: false` turns off Phoenix's own start and stop lines:
  # `TymeslotWeb.RequestLogger` writes one line per request from these events.
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint], log: false

  # Request log levels by path, matched as a prefix of `conn.path_info`, with
  # `:_` standing for any one segment. `TymeslotWeb.RequestLogger` writes the
  # raw request path, so a route that carries a capability token in its path
  # must be silenced here (`false`) or the token lands in the log. Controller
  # and LiveView logs still fire.
  #
  # A downstream overlay adds its own routes through
  # `:extra_request_log_suppressed_paths`; Core's default is empty.
  @core_request_log_levels [
    {["healthcheck"], :debug},
    {["auth", "verify-complete"], false},
    {["auth", "reset-password", :_], false},
    {["auth", "invitation", :_], false},
    {["auth", "oauth", "confirm", :_], false},
    {["email-change", :_], false},
    {["guest", :_], false},
    {["seat", :_], false},
    {["free-busy", :_], false},
    {["meeting-request", :_], false},
    {["verify-booking", :_], false},
    {["invite", :_], false},
    # Stripe's return pages for a paid booking: the meeting id in the path
    # leads to the meeting, and the cancelled page's retry link can carry the
    # booking's invitation token.
    {["themes", :_, "payment-processing", :_], false},
    {["themes", :_, "payment-cancelled", :_], false},
    {[:_, "poll", :_], false},
    # Exact patterns: `/:username/meeting/book` is the booking page of a
    # meeting type slugged "meeting". The meeting uid alone authorises
    # cancelling and rescheduling, so it is as sensitive as any token.
    {[:_, "meeting", :_, "cancel"], false},
    {[:_, "meeting", :_, "cancel-confirmed"], false},
    {[:_, "meeting", :_, "reschedule"], false},
    {[:_, "meeting", :_, "calendar.ics"], false},
    {[:_, "meeting", :_, "google-calendar"], false},
    # The same pages linked without a username (`MeetingLinkController`).
    {["meeting", :_, "cancel"], false},
    {["meeting", :_, "reschedule"], false},
    # A booking series' page: its uid is the booker's bearer, as a
    # meeting's is. `/:username/series` alone is a meeting type's page.
    {[:_, "series", :_], false},
    {["series", :_], false}
  ]

  @request_log_levels @core_request_log_levels ++
                        Application.compile_env(
                          :tymeslot,
                          :extra_request_log_suppressed_paths,
                          []
                        )

  @doc false
  @spec request_log_level(Plug.Conn.t()) :: Logger.level() | false
  def request_log_level(%Plug.Conn{path_info: path_info}) do
    # Enum.find rather than find_value: `false` is a level here, not a miss.
    case Enum.find(@request_log_levels, fn {pattern, _level} ->
           path_prefix?(pattern, path_info)
         end) do
      {_pattern, level} -> level
      nil -> :info
    end
  end

  defp path_prefix?([], _path_info), do: true
  defp path_prefix?([:_ | pattern], [_segment | rest]), do: path_prefix?(pattern, rest)
  defp path_prefix?([segment | pattern], [segment | rest]), do: path_prefix?(pattern, rest)
  defp path_prefix?(_pattern, _path_info), do: false

  # Called by RemoteIp on every request it runs for. Local functions rather
  # than MFAs naming `ClientIP` directly, so the plug options add no
  # compile-time dependency from the endpoint.
  @doc false
  @spec remote_ip_clients() :: [String.t()]
  def remote_ip_clients, do: ClientIP.remote_ip_clients()

  @doc false
  @spec remote_ip_proxies() :: [String.t()]
  def remote_ip_proxies, do: ClientIP.remote_ip_proxies()

  # After telemetry, so the redirect is logged under the same suppression
  # rules as the page it points at.
  plug TymeslotWeb.Plugs.TrailingSlashRedirectPlug
  plug TymeslotWeb.Plugs.RejectMalformedPathPlug

  # Use custom body reader to cache raw body for webhooks needed for signature verification
  # Length reduced to 5MB for security; webhooks are typically much smaller.
  # For multipart bodies `:length` covers only the parts held in memory, so files
  # need their own limit.
  plug Plug.Parsers,
    parsers: [:urlencoded, {:multipart, file_length: 5_000_000}, :json],
    pass: ["*/*"],
    body_reader: {TymeslotWeb.Plugs.WebhookBodyCachePlug, :read_body, []},
    json_decoder: Phoenix.json_library(),
    length: 5_000_000

  plug Plug.MethodOverride
  plug Plug.Head
  plug TymeslotWeb.Plugs.SessionPlug, @session_options

  defp dynamic_router(conn, _opts) do
    router = AppEnv.get_env(:tymeslot, :router, TymeslotWeb.Router)
    router.call(conn, router.init([]))
  end

  plug :dynamic_router
end
