defmodule CredoChecks.ContextDirection do
  @moduledoc """
  Flags a reference from one part of Core to a context it must not depend on.

  Each rule pairs a source directory with the contexts its files may not name.
  A file under the directory may not alias, call or otherwise mention a module
  at or below any of those contexts, written in full (`Tymeslot.Payments`) or
  through a multi-alias (`alias Tymeslot.{Payments, Locales}`). A context
  given as `{:exactly, aliases}` forbids that module alone, for a context
  module whose namespace also holds the modules below it.

  ## Rules

  - `lib/tymeslot/integrations/calendar/` may not name `Tymeslot.CustomFields`
    or `Tymeslot.Payments`. The calendar integration talks to providers; the
    text a booking puts in a calendar event is written in
    `Tymeslot.Meetings.CalendarEventBuilder` and `Tymeslot.Meetings.CalendarText`,
    which call down into it.
  - `lib/tymeslot/integrations/calendar/` and `lib/tymeslot/meetings/` may not
    name `Tymeslot.CalendarGrid`. The dashboard grid is built on both; what
    they need to know of a synced event (its series, the records keyed to
    it) lives in the calendar integration.
  - `lib/tymeslot/integrations/video/` may not name the module
    `Tymeslot.Integrations.Video`. The video context is built on the modules
    in that directory; they reach each other directly.
  - `lib/tymeslot/integrations/shared/` may not name
    `Tymeslot.Integrations.Calendar.Management` or the module
    `Tymeslot.Integrations.Video`. Both contexts are built on the shared
    layer, reconnect flagging included.
  - The calendar code below its context (`runtime/`, `caldav/`, `shared/`,
    `auth/tokens.ex`, `selection.ex`, `blocking.ex`, `primary_election.ex`,
    `integration_lookup.ex` and `integration_writes.ex`, all under
    `lib/tymeslot/integrations/calendar/`) may not name
    `Tymeslot.Integrations.Calendar.Management`. The context is built on
    them; they load integrations through `Calendar.IntegrationLookup` and
    save them through `Calendar.IntegrationWrites`.
  - `lib/tymeslot/integrations/calendar/`, `lib/tymeslot/integrations/video/`
    and `lib/tymeslot/integrations/video.ex` may not name the module
    `Tymeslot.Integrations.HealthCheck`. Its probes load integrations through
    both contexts; they reach `HealthCheck.UserRecovery` and
    `HealthCheck.Attention` directly.
  - `lib/tymeslot/emails/` and `lib/tymeslot/notifications/` may not name
    `Tymeslot.Bookings`. Bookings sends its emails and notifications; what
    they need of a booking (its links, its title) is read from
    `Tymeslot.Meetings`.
  - `lib/tymeslot/content_translations/` may not name `Tymeslot.Bookings` or
    `Tymeslot.Meetings`. Translation sits below both; a meeting as its
    attendee reads it is put together in `Tymeslot.Meetings.AttendeeView`,
    which calls down into it.

  Only direct references are seen: a shared module calling something that
  reads a context closes the same loop unnoticed. Docs and comments are not
  code and may name any context.

  Tests and migrations are exempt.
  """

  use Credo.Check,
    base_priority: :normal,
    category: :design,
    param_defaults: [rules: nil],
    explanations: [
      check: """
      Some parts of Core sit below others: a lower one must not depend on the
      product built on it, or the two can no longer change apart and the
      dependency graph turns into a loop. This check lists, per directory, the
      contexts its files may not name.

      Move the code that needs the forbidden context up into a module that
      already depends on it, and have that module call down.
      """,
      params: [
        rules:
          "Override the rules: a list of `{path_fragment, [forbidden_context_aliases]}`, " <>
            "where each forbidden context is an alias list such as `[:Tymeslot, :Payments]`, " <>
            "or `{:exactly, aliases}` to forbid that module but not the modules below it."
      ]
    ]

  alias Credo.IssueMeta
  alias Credo.SourceFile

  @management [:Tymeslot, :Integrations, :Calendar, :Management]
  @health_check {:exactly, [:Tymeslot, :Integrations, :HealthCheck]}

  @rules [
    {"lib/tymeslot/integrations/calendar/",
     [
       [:Tymeslot, :CalendarGrid],
       [:Tymeslot, :CustomFields],
       [:Tymeslot, :Payments],
       @health_check
     ]},
    {"lib/tymeslot/integrations/calendar/runtime/", [@management]},
    {"lib/tymeslot/integrations/calendar/caldav/", [@management]},
    {"lib/tymeslot/integrations/calendar/shared/", [@management]},
    {"lib/tymeslot/integrations/calendar/auth/tokens.ex", [@management]},
    {"lib/tymeslot/integrations/calendar/selection.ex", [@management]},
    {"lib/tymeslot/integrations/calendar/blocking.ex", [@management]},
    {"lib/tymeslot/integrations/calendar/primary_election.ex", [@management]},
    {"lib/tymeslot/integrations/calendar/integration_lookup.ex", [@management]},
    {"lib/tymeslot/integrations/calendar/integration_writes.ex", [@management]},
    {"lib/tymeslot/meetings/", [[:Tymeslot, :CalendarGrid]]},
    {"lib/tymeslot/integrations/video/",
     [
       {:exactly, [:Tymeslot, :Integrations, :Video]},
       @health_check
     ]},
    {"lib/tymeslot/integrations/video.ex", [@health_check]},
    {"lib/tymeslot/integrations/shared/",
     [
       @management,
       {:exactly, [:Tymeslot, :Integrations, :Video]}
     ]},
    {"lib/tymeslot/emails/", [[:Tymeslot, :Bookings]]},
    {"lib/tymeslot/notifications/", [[:Tymeslot, :Bookings]]},
    {"lib/tymeslot/content_translations/",
     [
       [:Tymeslot, :Bookings],
       [:Tymeslot, :Meetings]
     ]}
  ]

  @doc false
  @impl Credo.Check
  @spec run(SourceFile.t(), keyword()) :: list()
  def run(%SourceFile{} = source_file, params) do
    rules = Params.get(params, :rules, __MODULE__) || @rules
    filename = source_file.filename

    case forbidden_for(filename, rules) do
      [] ->
        []

      forbidden ->
        issue_meta = IssueMeta.for(source_file, params)

        source_file
        |> Credo.Code.prewalk(&traverse(&1, &2, forbidden))
        |> Enum.uniq()
        |> Enum.reverse()
        |> Enum.map(&issue_for(&1, issue_meta))
    end
  end

  defp forbidden_for(filename, rules) do
    if exempt?(filename) do
      []
    else
      Enum.flat_map(rules, fn {fragment, forbidden} ->
        if String.contains?(filename, fragment), do: forbidden, else: []
      end)
    end
  end

  defp exempt?(filename) do
    String.ends_with?(filename, ".exs") or
      String.contains?(filename, "/migrations/") or
      String.starts_with?(filename, "test/") or
      String.contains?(filename, "/test/")
  end

  # `alias Tymeslot.{Payments, Locales}`: the base and each member combine
  # into the full module name.
  defp traverse(
         {{:., _, [{:__aliases__, meta, base}, :{}]}, _, members},
         acc,
         forbidden
       )
       when is_list(base) do
    found =
      for {:__aliases__, _, member} <- members,
          context = match(base ++ member, forbidden),
          do: {meta[:line], context}

    # Replaced by an empty block so the walk does not visit the members on
    # their own, where a short member alias would be read as a full name.
    {{:__block__, [], []}, found ++ acc}
  end

  defp traverse({:__aliases__, meta, aliases} = ast, acc, forbidden) when is_list(aliases) do
    case match(aliases, forbidden) do
      nil -> {ast, acc}
      context -> {ast, [{meta[:line], context} | acc]}
    end
  end

  defp traverse(ast, acc, _forbidden), do: {ast, acc}

  defp match(aliases, forbidden) do
    Enum.find_value(forbidden, &forbidden_name(&1, aliases))
  end

  defp forbidden_name({:exactly, context}, aliases) when aliases == context, do: context
  defp forbidden_name({:exactly, _context}, _aliases), do: nil

  defp forbidden_name(context, aliases) do
    if List.starts_with?(aliases, context), do: context
  end

  defp issue_for({line, context}, issue_meta) do
    name = Enum.map_join(context, ".", &Atom.to_string/1)

    format_issue(issue_meta,
      message:
        "This directory may not depend on `#{name}`. Move the code that needs it " <>
          "into a module above both, and call down from there.",
      line_no: line,
      trigger: name
    )
  end
end
