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
  pipelines, route-level plugs and the `on_mount` hooks of its live_session)
  and the error pages the endpoint renders. The first four tests check that
  every route, hook, attendee email and theme a guest can meet is one of them.
  Modules declaring `:host` stop the walk: their strings never reach a guest.
  """
  use ExUnit.Case, async: true

  @moduletag :i18n
  @moduletag :utils

  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Emails.Templates.CalendarInvitation
  alias Tymeslot.GettextAudience.Graph
  alias Tymeslot.Integrations.Calendar.Recurrence.Summary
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
  # module.
  @attendee_locale_carriers [
    Tymeslot.Emails.EmailService.AppointmentEmails,
    Tymeslot.Emails.SeriesBuilder,
    Tymeslot.Notifications.ContentBuilder
  ]

  # Reached guest functions whose gettext domain is not a literal, with the
  # domains that expression can produce. Each entry needs a reason comment.
  @dynamic_lookups %{}

  setup_all do
    graph = Graph.build(Graph.app_modules())

    audiences = Map.new(graph.audiences, fn {module, {audience, _host}} -> {module, audience} end)

    host_functions =
      for {module, {:guest, host}} <- graph.audiences,
          {fun, arity} <- host,
          into: MapSet.new(),
          do: {module, fun, arity}

    barrier? = &barrier?(&1, audiences, host_functions)
    routes = guest_routes()
    route_roots = route_roots(routes)

    %{
      graph: graph,
      audiences: audiences,
      barrier?: barrier?,
      routes: routes,
      route_roots: route_roots,
      reached: reach_from_guests(graph, audiences, route_roots, barrier?)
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
    audiences: audiences
  } do
    callers =
      callers_of(graph, {RecipientLocale, :attendee_locale, 1}) -- @attendee_locale_carriers

    assert callers != []
    assert Enum.reject(callers, &(audiences[&1] == :guest)) == []

    carrier_domains =
      for {{module, _fun, _arity} = mfa, _domains} <- graph.domains,
          module in @attendee_locale_carriers,
          do: mfa

    assert carrier_domains == []

    templates =
      for module <- Graph.app_modules(),
          String.starts_with?(inspect(module), "Tymeslot.Emails.Templates."),
          Keyword.has_key?(module.__info__(:functions), :render),
          do: module

    assert templates != []
    assert Enum.reject(templates, &Map.has_key?(audiences, &1)) == []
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
    test "translate strings in guest domains only", %{graph: graph, reached: reached} do
      guest_domains = MapSet.new(Audience.guest_domains())

      offending =
        for {mfa, _parent} <- reached,
            domain <- Map.get(graph.domains, mfa, MapSet.new()),
            domain not in guest_domains,
            do: {domain, mfa}

      assert offending == [], violations(offending, reached)
    end

    test "include the recurrence summary the calendar invitation shows", %{
      graph: graph,
      barrier?: barrier?
    } do
      summary = {Summary, :describe, 2}

      reached =
        Graph.reach(
          graph,
          functions_of(graph, CalendarInvitation),
          barrier?
        )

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
      graph: graph,
      barrier?: barrier?
    } do
      reached = Graph.reach(graph, functions_of(graph, Attendee), barrier?)

      anchors = [
        {NumberValidator, :validate, 2},
        {SelectValidator, :validate, 3},
        {Orchestrator, :submit_booking, 2}
      ]

      assert Enum.reject(anchors, &Map.has_key?(reached, &1)) == []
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

  defp functions_of(graph, module) do
    for {{^module, _fun, _arity} = mfa, _calls} <- graph.calls, do: mfa
  end

  # Every function of a :guest module is a root, with the guest routes' hooks
  # and plugs and @endpoint_roots; the barrier keeps the host_functions out.
  defp reach_from_guests(graph, audiences, route_roots, barrier?) do
    missing = Enum.reject(@endpoint_roots ++ route_roots, &Map.has_key?(graph.calls, &1))
    if missing != [], do: raise("no such root function: #{inspect(missing)}")

    roots =
      for {{module, _fun, _arity} = mfa, _calls} <- graph.calls,
          audiences[module] == :guest,
          do: mfa

    Graph.reach(graph, @endpoint_roots ++ route_roots ++ roots, barrier?)
  end

  defp barrier?({module, _fun, _arity} = mfa, audiences, host_functions),
    do: audiences[module] == :host or MapSet.member?(host_functions, mfa)

  defp violations(offending, reached) do
    by_domain =
      offending
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.sort()
      |> Enum.map_join("\n\n", fn {domain, mfas} ->
        lines =
          mfas
          |> Enum.sort()
          |> Enum.map_join(
            "\n",
            &"  #{format_mfa(&1)}\n    via #{format_path(Graph.path(reached, &1))}"
          )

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
