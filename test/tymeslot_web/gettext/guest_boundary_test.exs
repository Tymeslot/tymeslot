defmodule TymeslotWeb.Gettext.GuestBoundaryTest do
  @moduledoc """
  Proves, from the compiled call graph, which gettext domains a booking guest
  can see: every function a guest surface can reach names only
  `TymeslotWeb.Gettext.Audience.guest_domains/0`. A booking-only locale
  translates exactly those domains, so a host-domain string reachable from a
  guest surface would render in English on a page or in an email that is
  otherwise in the guest's language.

  The guest surfaces are the modules declaring `use TymeslotWeb.Gettext.Audience,
  :guest`, plus what a guest route runs before its serving module (the guest
  pipelines, route-level plugs and the `on_mount` hooks of its live_session),
  the error pages the endpoint renders, and the modules that carry the
  attendee's locale into an email payload. The first five tests check that
  every route, hook, attendee email, guest-addressed template and theme a
  guest can meet is one of them. Modules declaring `:host` stop the walk:
  their strings never reach a guest.
  """
  use ExUnit.Case, async: true

  @moduletag :i18n
  @moduletag :utils

  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Emails.Templates.AdminAlert
  alias Tymeslot.Emails.Templates.AdminAlertDigest
  alias Tymeslot.Emails.Templates.BookingApprovalRequest
  alias Tymeslot.Emails.Templates.CalendarInvitation
  alias Tymeslot.Emails.Templates.RescheduleRequestExpired
  alias Tymeslot.Emails.Templates.RescheduleRequestUnanswered
  alias Tymeslot.GettextAudience.Graph
  alias Tymeslot.Integrations.Calendar.Recurrence.Summary
  alias Tymeslot.Locales
  alias Tymeslot.Security.FieldValidators.NumberValidator
  alias Tymeslot.Security.FieldValidators.SelectValidator
  alias TymeslotWeb.Gettext.Audience
  alias TymeslotWeb.Hooks.ThemeHook
  alias TymeslotWeb.Live.Scheduling.Handlers.BookingSubmissionHandlerComponent
  alias TymeslotWeb.Plugs.ThemeProtectionPlug
  alias TymeslotWeb.Themes.Core.Registry
  alias TymeslotWeb.Themes.Quill.Voice, as: QuillVoice
  alias TymeslotWeb.Themes.Shared.Journey.Facts.Attendee
  alias TymeslotWeb.Themes.Shared.Journey.Navigators.Paged

  # The pipelines that serve a guest: booking pages, the embed notice, the
  # token-gated guest pages and the public calendar feeds.
  @guest_pipelines [:theme_browser, :embed_notice, :guest_browser, :public_feed]

  # Rendered by the endpoint, so no route reaches them: the error pages (the
  # branded 404 is a template function Phoenix calls by name).
  @endpoint_roots [
    {TymeslotWeb.ErrorHTML, :render, 2},
    {TymeslotWeb.ErrorHTML, :"404", 1}
  ]

  # Modules that call `RecipientLocale.attendee_locale/1` only to hand the
  # attendee's locale on, translating nothing themselves (the test checks
  # that): the payload builders copy it into the details a template renders
  # later, and `AppointmentEmails` passes it to `IcsGenerator`, a :guest
  # module. Their functions are walked as guest roots, so a helper they call
  # is held to the guest domains too.
  @attendee_locale_carriers [
    Tymeslot.Emails.EmailService.AppointmentEmails,
    Tymeslot.Emails.SeriesBuilder,
    Tymeslot.Notifications.ContentBuilder
  ]

  # How an email template resolves its recipient's locale, read from the calls
  # its own functions make. A template resolving a locale the booking pages
  # offer is addressed to a guest.
  @guest_locale_resolvers [
    {RecipientLocale, :attendee_locale, 1},
    {Locales, :booking_default_locale, 0}
  ]

  @host_locale_resolvers [
    {RecipientLocale, :locale_for, 1},
    {RecipientLocale, :locale_for_user_id, 1},
    {RecipientLocale, :organizer_locale, 1},
    {RecipientLocale, :with_user_id_locale, 2},
    {RecipientLocale, :with_user_locale, 2}
  ]

  # Email templates that resolve no locale themselves, because the sender
  # passes one in or renders them inside it, with who receives each. Every
  # template that resolves no locale must be listed here, and no other.
  @caller_localised_templates %{
    # The instance's configured admin recipient.
    AdminAlert => :host,
    AdminAlertDigest => :host,
    # The host, in their own locale (`send_booking_approval_request/5`).
    BookingApprovalRequest => :host,
    # The host, told their booking lapsed; the invitee gets
    # `BookingRequestOutcome`.
    RescheduleRequestExpired => :host,
    # The host, told the attendee never answered their request.
    RescheduleRequestUnanswered => :host
  }

  # Reached guest functions whose gettext domain is not a literal, with the
  # domains that expression can produce. Each entry needs a reason comment.
  @dynamic_lookups %{}

  setup_all do
    graph = Graph.build(Graph.app_modules())

    audiences = Map.new(graph.audiences, fn {module, {audience, _host}} -> {module, audience} end)
    routes = guest_routes()
    route_roots = route_roots(routes)
    roots = guest_roots(graph, route_roots)

    %{
      graph: graph,
      audiences: audiences,
      routes: routes,
      route_roots: route_roots,
      roots: roots,
      reached: Graph.guest_reach(graph, roots)
    }
  end

  test "every guest route is served by a :guest module", %{audiences: audiences, routes: routes} do
    # A route the probe path matches to another route would be skipped by
    # guest_routes/0.
    assert for(
             route <- TymeslotWeb.Router.__routes__(),
             pipe_through(route) == :error,
             do: route.path
           ) == []

    serving = for {route, _pipe_through} <- routes, uniq: true, do: serving_module(route)

    assert serving != []
    assert Enum.reject(serving, &(audiences[&1] == :guest)) == []

    # A controller renders through the view Phoenix derives from its name
    # (`FooController` -> `FooHTML`), which the controller names only as plug
    # options, so the walk cannot reach it from the controller.
    views =
      for module <- serving,
          view = derived_view(module),
          Code.ensure_loaded?(view),
          uniq: true,
          do: view

    assert views != []
    assert Enum.reject(views, &(audiences[&1] == :guest)) == []
  end

  test "every hook and plug a guest route runs before its page is walked", %{
    route_roots: route_roots,
    reached: reached
  } do
    # A :host hook or plug would be a barrier, leaving its strings unchecked.
    assert Enum.reject(route_roots, &Map.has_key?(reached, &1)) == []

    assert {ThemeHook, :on_mount, 4} in route_roots
    assert {TymeslotWeb.Router, :theme_browser, 2} in route_roots
    assert Map.has_key?(reached, {ThemeProtectionPlug, :call, 2})
  end

  test "every email rendered in the attendee's locale is a :guest module", %{
    graph: graph,
    audiences: audiences,
    reached: reached
  } do
    callers =
      callers_of(graph, {RecipientLocale, :attendee_locale, 1}) -- @attendee_locale_carriers

    assert callers != []
    assert Enum.reject(callers, &(audiences[&1] == :guest)) == []

    carrier_functions = Enum.flat_map(@attendee_locale_carriers, &functions_of(graph, &1))

    assert carrier_functions != []
    assert Enum.reject(carrier_functions, &Map.has_key?(reached, &1)) == []
    assert Enum.filter(carrier_functions, &Map.has_key?(graph.domains, &1)) == []
  end

  test "every email template addressed to a guest is a :guest module", %{
    graph: graph,
    audiences: audiences
  } do
    templates = email_templates()

    assert templates != []
    assert Enum.reject(templates, &Map.has_key?(audiences, &1)) == []

    resolvers = Map.new(templates, &{&1, locale_resolvers(graph, &1)})

    to_guests =
      for {template, calls} <- resolvers,
          Enum.any?(@guest_locale_resolvers, &(&1 in calls)),
          do: template

    assert to_guests != []
    assert Enum.reject(to_guests, &(audiences[&1] == :guest)) == []

    caller_localised = for {template, []} <- resolvers, do: template

    assert Enum.sort(caller_localised) == Enum.sort(Map.keys(@caller_localised_templates))

    assert for(
             {template, audience} <- @caller_localised_templates,
             audiences[template] != audience,
             do: template
           ) == []
  end

  test "every theme module is a :guest module", %{audiences: audiences} do
    themes =
      for {_key, %{module: module}} <- Registry.all_themes(),
          theme_module <- [module, module.live_view_module()],
          do: theme_module

    assert themes != []
    assert Enum.reject(themes, &(audiences[&1] == :guest)) == []
  end

  describe "guest-reachable functions" do
    test "translate strings in guest domains only", %{graph: graph, roots: roots} do
      offending = Graph.violations(graph, roots, Audience.guest_domains())

      assert offending == [], violations(offending)
    end

    test "include the recurrence summary the calendar invitation shows", %{graph: graph} do
      summary = {Summary, :describe, 2}
      reached = Graph.guest_reach(graph, functions_of(graph, CalendarInvitation))

      assert Map.has_key?(reached, summary)

      summary_domains =
        for {{Summary, _fun, _arity} = mfa, domains} <- graph.domains,
            Map.has_key?(reached, mfa),
            domain <- domains,
            uniq: true,
            do: domain

      assert summary_domains != []
      assert summary_domains -- Audience.guest_domains() == []
    end

    # A journey hands its facts, navigator and voice over as module literals;
    # these anchors keep the walk through them, down to the booking submit.
    test "include the booking journey's facts, navigator, voice and submit", %{
      reached: reached
    } do
      anchors = [
        {Attendee, :handle, 3},
        {BookingSubmissionHandlerComponent, :submit_booking, 2},
        {Paged, :continue, 2},
        {QuillVoice, :text, 2}
      ]

      assert Enum.reject(anchors, &Map.has_key?(reached, &1)) == []
    end

    # The booking form picks a field validator, and the booking submitter, by
    # module literal, and the real submitter comes through the demo provider's
    # default; these anchors keep the walk through all three.
    test "include the booking form's field validators and the real booking submit", %{
      graph: graph
    } do
      reached = Graph.guest_reach(graph, functions_of(graph, Attendee))

      anchors = [
        {NumberValidator, :validate, 2},
        {SelectValidator, :validate, 3},
        {Orchestrator, :submit_booking, 2}
      ]

      assert Enum.reject(anchors, &Map.has_key?(reached, &1)) == []
    end

    test "hand over no app behaviour as a module literal the walk has not classified", %{
      graph: graph,
      reached: reached
    } do
      unclassified = Graph.unclassified_literals(graph, reached)

      assert unclassified == [], """
      Guest-reachable functions hold module literals implementing app behaviours
      the call graph neither follows nor knowingly skips. Add each behaviour to
      Graph's @literal_behaviours when its callbacks run for a guest, or to
      @unfollowed_behaviours with the reason they do not:

      #{Enum.map_join(unclassified, "\n", fn {behaviour, literal, mfa, path} -> "  #{inspect(behaviour)}: #{inspect(literal)} in #{format_mfa(mfa)}\n    via #{format_path(path)}" end)}
      """

      held =
        for {_mfa, behaviour, _literal} <- Graph.behaviour_literals(graph, reached),
            into: MapSet.new(),
            do: behaviour

      stale = Enum.reject(Map.keys(Graph.unfollowed_behaviours()), &MapSet.member?(held, &1))

      assert stale == [],
             "@unfollowed_behaviours lists behaviours no guest-reachable function " <>
               "holds a literal of: #{inspect(stale)}"
    end

    test "look up a non-literal domain only where @dynamic_lookups accounts for it", %{
      graph: graph,
      reached: reached
    } do
      unaccounted =
        for mfa <- graph.dynamic,
            Map.has_key?(reached, mfa),
            not Map.has_key?(@dynamic_lookups, mfa),
            do: {mfa, Graph.path(reached, mfa)}

      assert unaccounted == [], """
      Guest-reachable functions look up a gettext domain that is not a literal.
      List each in @dynamic_lookups with the domains it can produce, or stop the
      walk with a :host module upstream when a guest never sees the string:

      #{Enum.map_join(unaccounted, "\n", fn {mfa, path} -> "  #{format_mfa(mfa)}\n    via #{format_path(path)}" end)}
      """

      guest_domains = Audience.guest_domains()

      assert for({mfa, domains} <- @dynamic_lookups, domains -- guest_domains != [], do: mfa) ==
               []
    end
  end

  # `__routes__/0` leaves the pipelines out, so the route is matched again
  # with each parameter filled in. A glob takes more segments than any other
  # route has, or the probe would match a shorter route declared before it.
  defp pipe_through(route) do
    path =
      route.path
      |> String.replace(~r{\*[^/]+}, Enum.join(List.duplicate("x", 8), "/"))
      |> String.replace(~r{:[^/]+}, "x")

    method =
      if route.verb == :*, do: "GET", else: route.verb |> Atom.to_string() |> String.upcase()

    expected = route.path

    case Phoenix.Router.route_info(TymeslotWeb.Router, method, path, "localhost") do
      %{route: ^expected, pipe_through: pipe_through} -> {:ok, pipe_through}
      _other -> :error
    end
  end

  defp guest_routes do
    for route <- TymeslotWeb.Router.__routes__(),
        {:ok, pipe_through} <- [pipe_through(route)],
        Enum.any?(pipe_through, &(&1 in @guest_pipelines)),
        do: {route, pipe_through}
  end

  # What a guest route runs before its serving module: each pipeline (a
  # function of the router), each route-level module plug, and each `on_mount`
  # hook of its live_session.
  defp route_roots(routes) do
    for {route, pipe_through} <- routes,
        root <- Enum.map(pipe_through, &plug_root/1) ++ on_mount_roots(route),
        uniq: true,
        do: root
  end

  defp plug_root(plug) do
    if function_exported?(TymeslotWeb.Router, plug, 2),
      do: {TymeslotWeb.Router, plug, 2},
      else: {plug, :call, 2}
  end

  defp on_mount_roots(%{metadata: %{phoenix_live_view: {_view, _action, _opts, live_session}}}) do
    for %{function: hook} <- Map.get(live_session.extra, :on_mount, []) do
      info = Function.info(hook)
      {info[:module], info[:name], info[:arity]}
    end
  end

  defp on_mount_roots(_route), do: []

  defp serving_module(%{metadata: %{phoenix_live_view: {live_view, _action, _opts, _extra}}}),
    do: live_view

  defp serving_module(%{plug: plug}), do: plug

  # The view a controller's name derives, or nil for a LiveView or a
  # controller with no such module.
  defp derived_view(module) do
    name = Atom.to_string(module)

    if String.ends_with?(name, "Controller"),
      do: Module.safe_concat([String.replace_suffix(name, "Controller", "HTML")])
  rescue
    ArgumentError -> nil
  end

  defp callers_of(graph, target) do
    for {{module, _fun, _arity}, calls} <- graph.calls,
        MapSet.member?(calls, target),
        module != elem(target, 0),
        uniq: true,
        do: module
  end

  defp email_templates do
    for module <- Graph.app_modules(),
        String.starts_with?(inspect(module), "Tymeslot.Emails.Templates."),
        Keyword.has_key?(module.__info__(:functions), :render),
        do: module
  end

  # The locale resolvers `template`'s own functions call.
  defp locale_resolvers(graph, template) do
    for mfa <- functions_of(graph, template),
        resolver <- @guest_locale_resolvers ++ @host_locale_resolvers,
        MapSet.member?(graph.calls[mfa], resolver),
        uniq: true,
        do: resolver
  end

  defp functions_of(graph, module) do
    for {{^module, _fun, _arity} = mfa, _calls} <- graph.calls, do: mfa
  end

  # Every function of a :guest module is a root, with the guest routes' hooks
  # and plugs, @endpoint_roots and @attendee_locale_carriers; the walk keeps
  # the host_functions out.
  defp guest_roots(graph, route_roots) do
    carrier_roots = Enum.flat_map(@attendee_locale_carriers, &functions_of(graph, &1))
    explicit = @endpoint_roots ++ route_roots

    missing = Enum.reject(explicit, &Map.has_key?(graph.calls, &1))
    if missing != [], do: raise("no such root function: #{inspect(missing)}")

    explicit ++ carrier_roots ++ Graph.guest_roots(graph)
  end

  defp violations(offending) do
    by_domain =
      offending
      |> Enum.group_by(&elem(&1, 0), &Tuple.delete_at(&1, 0))
      |> Enum.sort()
      |> Enum.map_join("\n\n", fn {domain, entries} ->
        lines =
          Enum.map_join(entries, "\n", fn {mfa, path} ->
            "  #{format_mfa(mfa)}\n    via #{format_path(path)}"
          end)

        "#{domain}:\n#{lines}"
      end)

    """
    Guest-reachable functions translate strings in domains a booking-only
    locale does not cover. Move each string a guest sees into a guest domain,
    or declare the module :host (or the function in host_functions) when a
    guest never sees it:

    #{by_domain}
    """
  end

  defp format_path(path), do: Enum.map_join(path, " -> ", &format_mfa/1)

  defp format_mfa({module, fun, arity}), do: "#{inspect(module)}.#{fun}/#{arity}"
end
