defmodule TymeslotWeb.Gettext.GuestBoundaryTest do
  @moduledoc """
  Proves, from the compiled call graph, which gettext domains a booking guest
  can see: every function a guest surface can reach names only
  `TymeslotWeb.Gettext.Audience.guest_domains/0`. A booking-only locale
  translates exactly those domains, so a host-domain string reachable from a
  guest surface would render in English on a page or in an email that is
  otherwise in the guest's language.

  The guest surfaces are the modules declaring `use TymeslotWeb.Gettext.Audience,
  :guest`, plus `@pipeline_roots`; the first three tests check that every
  route, attendee email and theme a guest can meet is one of them. Modules
  declaring `:host` stop the walk: their strings never reach a guest.
  """
  use ExUnit.Case, async: true

  @moduletag :i18n
  @moduletag :utils

  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Emails.Templates.CalendarInvitation
  alias Tymeslot.GettextAudience.Graph
  alias Tymeslot.Integrations.Calendar.Recurrence.Summary
  alias TymeslotWeb.Gettext.Audience
  alias TymeslotWeb.Live.Scheduling.Handlers.BookingSubmissionHandlerComponent
  alias TymeslotWeb.Themes.Core.Registry
  alias TymeslotWeb.Themes.Quill.Voice, as: QuillVoice
  alias TymeslotWeb.Themes.Shared.Journey.Facts.Attendee
  alias TymeslotWeb.Themes.Shared.Journey.Navigators.Paged

  # The pipelines that serve a guest: booking pages, the embed notice, the
  # token-gated guest pages and the public calendar feeds.
  @guest_pipelines [:theme_browser, :embed_notice, :guest_browser, :public_feed]

  # Applied by the guest pipelines or the endpoint, so no route names them:
  # the root layouts of the booking pages and of the guest token pages, the
  # error pages the endpoint renders (the branded 404 is a template function
  # Phoenix calls by name), and the stale-form retry notice.
  @pipeline_roots [
    {TymeslotWeb.Layouts, :scheduling_root, 1},
    {TymeslotWeb.Layouts, :root, 1},
    {TymeslotWeb.ErrorHTML, :render, 2},
    {TymeslotWeb.ErrorHTML, :"404", 1},
    {TymeslotWeb.Plugs.ForgeryProtection, :protect_from_forgery, 2}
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

    %{
      graph: graph,
      audiences: audiences,
      barrier?: barrier?,
      reached: reach_from_guests(graph, audiences, barrier?)
    }
  end

  test "every guest route is served by a :guest module", %{audiences: audiences} do
    routes = Enum.map(TymeslotWeb.Router.__routes__(), &{&1, pipe_through(&1)})

    # A route the probe path matches to another route would be skipped below.
    assert for({route, :error} <- routes, do: route.path) == []

    serving =
      for {route, {:ok, pipe_through}} <- routes,
          Enum.any?(pipe_through, &(&1 in @guest_pipelines)),
          uniq: true,
          do: {route.path, serving_module(route)}

    assert serving != []

    assert Enum.reject(serving, fn {_path, module} -> audiences[module] == :guest end) == []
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

  defp serving_module(%{metadata: %{phoenix_live_view: {live_view, _action, _opts, _extra}}}),
    do: live_view

  defp serving_module(%{plug: plug}), do: plug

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

  # Every function of a :guest module is a root, with @pipeline_roots; the
  # barrier keeps the host_functions out.
  defp reach_from_guests(graph, audiences, barrier?) do
    missing = Enum.reject(@pipeline_roots, &Map.has_key?(graph.calls, &1))
    if missing != [], do: raise("@pipeline_roots names no such function: #{inspect(missing)}")

    roots =
      for {{module, _fun, _arity} = mfa, _calls} <- graph.calls,
          audiences[module] == :guest,
          do: mfa

    Graph.reach(graph, @pipeline_roots ++ roots, barrier?)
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
