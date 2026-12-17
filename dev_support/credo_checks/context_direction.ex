defmodule CredoChecks.ContextDirection do
  @moduledoc """
  Flags a reference from one part of Core to a context it must not depend on.

  Each rule pairs a source directory with the contexts its files may not name.
  A file under the directory may not alias, call or otherwise mention a module
  at or below any of those contexts, written in full (`Tymeslot.Payments`),
  through a multi-alias (`alias Tymeslot.{Payments, Locales}`) or through an
  alias the file declares (`alias Tymeslot.Integrations.Calendar` followed by
  `Calendar.Management.fetch(...)`, or `alias Tymeslot.Payments, as: Pay`).
  A context given as `{:exactly, aliases}` forbids that module alone, for a
  context module whose namespace also holds the modules below it.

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
  - `video_integration_schema.ex` and `provider_config.ex`, both under
    `lib/tymeslot/integrations/video/`, may not name
    `Tymeslot.Integrations.Video.Providers` or a module below it, its
    `ProviderRegistry` included. The providers are built on both; what the
    schema needs to know of a provider is plain data in `ProviderConfig`.
  - `lib/tymeslot/integrations/shared/` may not name
    `Tymeslot.Integrations.Calendar.Management`, the module
    `Tymeslot.Integrations.Calendar` or the module
    `Tymeslot.Integrations.Video`. Both contexts are built on the shared
    layer, reconnect flagging included.
  - The calendar code below its context (`runtime/`, `caldav/`, `shared/`,
    `auth/tokens.ex`, `selection.ex`, `blocking.ex`, `primary_election.ex`,
    `integration_lookup.ex` and `integration_writes.ex`, all under
    `lib/tymeslot/integrations/calendar/`) may not name
    `Tymeslot.Integrations.Calendar.Management` or the module
    `Tymeslot.Integrations.Calendar`, the facade over it. The context is built
    on them; they load integrations through `Calendar.IntegrationLookup` and
    save them through `Calendar.IntegrationWrites`. The other modules below
    `Tymeslot.Integrations.Calendar` stay open to them.
  - `lib/tymeslot/integrations/calendar/`, `lib/tymeslot/integrations/video/`
    and `lib/tymeslot/integrations/video.ex` may not name the module
    `Tymeslot.Integrations.HealthCheck`. Its probes load integrations through
    both contexts; they reach `HealthCheck.UserRecovery` and
    `HealthCheck.Attention` directly.
  - `lib/tymeslot/emails/` and `lib/tymeslot/notifications/` may not name
    `Tymeslot.Bookings`. Bookings sends its emails and notifications; what
    they need of a booking (its links, its title) is read from
    `Tymeslot.Meetings`.
  - `lib/tymeslot/emails/` may not name `Tymeslot.Notifications`.
    Notifications is built on Emails: its handlers render and send through
    it, and the table of email actions and their handlers
    (`Tymeslot.Notifications.EmailActions`) lives with the handlers.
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
  @calendar_facade {:exactly, [:Tymeslot, :Integrations, :Calendar]}
  @low_level_calendar [@management, @calendar_facade]
  @health_check {:exactly, [:Tymeslot, :Integrations, :HealthCheck]}
  @assessor [:Tymeslot, :Integrations, :HealthCheck, :Assessor]
  @video_providers [:Tymeslot, :Integrations, :Video, :Providers]

  @rules [
    {"lib/tymeslot/integrations/calendar/",
     [
       [:Tymeslot, :CalendarGrid],
       [:Tymeslot, :CustomFields],
       [:Tymeslot, :Payments],
       @health_check,
       @assessor
     ]},
    {"lib/tymeslot/integrations/calendar/runtime/", @low_level_calendar},
    {"lib/tymeslot/integrations/calendar/caldav/", @low_level_calendar},
    {"lib/tymeslot/integrations/calendar/shared/", @low_level_calendar},
    {"lib/tymeslot/integrations/calendar/auth/tokens.ex", @low_level_calendar},
    {"lib/tymeslot/integrations/calendar/selection.ex", @low_level_calendar},
    {"lib/tymeslot/integrations/calendar/blocking.ex", @low_level_calendar},
    {"lib/tymeslot/integrations/calendar/primary_election.ex", @low_level_calendar},
    {"lib/tymeslot/integrations/calendar/integration_lookup.ex", @low_level_calendar},
    {"lib/tymeslot/integrations/calendar/integration_writes.ex", @low_level_calendar},
    {"lib/tymeslot/meetings/", [[:Tymeslot, :CalendarGrid]]},
    {"lib/tymeslot/integrations/video/",
     [
       {:exactly, [:Tymeslot, :Integrations, :Video]},
       @health_check,
       @assessor
     ]},
    {"lib/tymeslot/integrations/video/video_integration_schema.ex", [@video_providers]},
    {"lib/tymeslot/integrations/video/provider_config.ex", [@video_providers]},
    {"lib/tymeslot/integrations/video.ex", [@health_check, @assessor]},
    {"lib/tymeslot/integrations/shared/",
     [
       @management,
       @calendar_facade,
       {:exactly, [:Tymeslot, :Integrations, :Video]}
     ]},
    {"lib/tymeslot/emails/", [[:Tymeslot, :Bookings], [:Tymeslot, :Notifications]]},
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
        aliases = Credo.Code.prewalk(source_file, &collect_alias/2, %{})

        source_file
        |> Credo.Code.prewalk(&traverse(&1, &2, forbidden, aliases))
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

  # The aliases a file declares, from the name they introduce to the full
  # module: `alias A.B` and `alias A.B, as: C` and `alias A.{B, C}`. One
  # declared against an earlier alias (`alias B.C` after `alias A.B`) is
  # resolved as it is collected.
  defp collect_alias({:alias, _, [{:__aliases__, _, full} | opts]} = ast, acc)
       when is_list(full) do
    name = alias_name(full, opts)
    {ast, Map.put(acc, name, resolve(full, acc))}
  end

  defp collect_alias(
         {:alias, _, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, members} | _opts]} = ast,
         acc
       )
       when is_list(base) do
    base = resolve(base, acc)

    acc =
      Enum.reduce(members, acc, fn
        {:__aliases__, _, member}, acc when is_list(member) ->
          Map.put(acc, List.last(member), base ++ member)

        _other, acc ->
          acc
      end)

    {ast, acc}
  end

  defp collect_alias(ast, acc), do: {ast, acc}

  defp alias_name(full, [opts]) when is_list(opts) do
    case Keyword.get(opts, :as) do
      {:__aliases__, _, [name]} -> name
      _other -> List.last(full)
    end
  end

  defp alias_name(full, _opts), do: List.last(full)

  # Replaces a leading alias with the module it stands for: `Calendar.Management`
  # becomes `Tymeslot.Integrations.Calendar.Management` after
  # `alias Tymeslot.Integrations.Calendar`.
  defp resolve([first | rest] = aliases, declared) when is_atom(first) do
    case declared do
      %{^first => full} -> full ++ rest
      _none -> aliases
    end
  end

  defp resolve(aliases, _declared), do: aliases

  # A name written through an alias is read as the module it stands for,
  # unless the declaration itself names a forbidden context: that line is
  # reported already, and one report per cause is enough.
  defp match_reference([first | rest] = aliases, forbidden, declared) when is_atom(first) do
    case declared do
      %{^first => full} -> unless match(full, forbidden), do: match(full ++ rest, forbidden)
      _none -> match(aliases, forbidden)
    end
  end

  defp match_reference(aliases, forbidden, _declared), do: match(aliases, forbidden)

  # `alias Tymeslot.{Payments, Locales}`: the base and each member combine
  # into the full module name.
  defp traverse(
         {{:., _, [{:__aliases__, meta, base}, :{}]}, _, members},
         acc,
         forbidden,
         declared
       )
       when is_list(base) do
    base = resolve(base, declared)

    found =
      for {:__aliases__, _, member} <- members,
          context = match(base ++ member, forbidden),
          do: {meta[:line], context}

    # Replaced by an empty block so the walk does not visit the members on
    # their own, where a short member alias would be read as a full name.
    {{:__block__, [], []}, found ++ acc}
  end

  defp traverse({:__aliases__, meta, aliases} = ast, acc, forbidden, declared)
       when is_list(aliases) do
    case match_reference(aliases, forbidden, declared) do
      nil -> {ast, acc}
      context -> {ast, [{meta[:line], context} | acc]}
    end
  end

  defp traverse(ast, acc, _forbidden, _declared), do: {ast, acc}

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
