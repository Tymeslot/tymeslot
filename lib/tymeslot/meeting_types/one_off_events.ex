defmodule Tymeslot.MeetingTypes.OneOffEvents do
  @moduledoc """
  One-off events: a training, a webinar or a talk that takes place once, set
  up from Quick Add in a single step.

  Underneath, an event is a fixed-date group meeting type
  (`Tymeslot.MeetingTypes.FixedDates`) with exactly one planned session
  (`Tymeslot.Meetings.PlannedSessions`), flagged `one_off` so the dashboard
  lists it under events rather than among the host's regular meeting types.
  Everything else is what such a type already does: people sign up through
  its link until registration closes, the session is on the host's calendar
  from the start, and once it is over the type drops off the booking page.

  The type is checked like one saved from the meeting-type form
  (`FormValidation.check/3`: group-bookings access, ownership of the venue,
  video integration and calendar), and the type and its session are stored
  together or not at all. The host needs a calendar people can book
  through (`BookingEligibility`), as the public booking page does
  (`Tymeslot.Scheduling.LinkAccessPolicy.check_public_readiness/1`):
  without one, nobody could sign up for the event.

  Once its sessions are over, an event is archived (`archive_finished/1`,
  daily), so it stops counting towards the host's total of meeting types
  (`Tymeslot.AccountLimits.AccountTotals`) while it stays listed under events.
  A session planned on it again brings it back (`reopen/1`).
  """

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.BookingEligibility
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.{BookingCalendar, FormValidation, MeetingTypeQueries}
  alias Tymeslot.MeetingTypes.{MeetingTypeSchema, SlugRules, Slugs, Telemetry}
  alias Tymeslot.Repo
  alias Tymeslot.Utils.TextLength
  alias Tymeslot.Validation.Constraints

  @type location :: {:venue, pos_integer()} | {:video, pos_integer()}

  @type params :: %{
          required(:user_id) => pos_integer(),
          required(:name) => String.t(),
          required(:starts_at) => DateTime.t(),
          required(:duration_minutes) => pos_integer(),
          required(:max_participants) => pos_integer(),
          required(:location) => location(),
          optional(:description) => String.t() | nil,
          optional(:registration_closes_at) => DateTime.t() | nil,
          optional(:calendar_integration_id) => pos_integer() | nil,
          optional(:target_calendar_id) => String.t() | nil
        }

  @doc """
  Creates the event's meeting type and plans its session, returning both.

  The name is the event's title. Names are unique per host, so when the
  host already has a meeting type of that name (a monthly workshop planned
  again), the new type is named after the title and its date instead
  ("Workshop · 2026-11-03"), numbered on when that is taken as well; the
  existing type is never touched. The link is derived from the name too,
  and made random only when the host could not have that one: another
  meeting type or a booking page of theirs holds it, or it is reserved, too
  long or empty.
  """
  @spec create(params()) ::
          {:ok, %{meeting_type: map(), session: map()}}
          | {:error, atom() | Ecto.Changeset.t() | term()}
  def create(%{user_id: user_id} = params) do
    attrs = type_attrs(params, MeetingTypeQueries.list_all_meeting_types(user_id))

    with :ok <- check_bookable_calendar(user_id),
         :ok <- FormValidation.check(user_id, attrs) do
      result =
        Repo.transaction(fn ->
          with {:ok, meeting_type} <- MeetingTypes.create_meeting_type(attrs),
               {:ok, session} <-
                 PlannedSessions.add(meeting_type, user_id, params.starts_at,
                   registration_closes_at: Map.get(params, :registration_closes_at)
                 ) do
            %{meeting_type: meeting_type, session: session}
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end)

      report_created(result)
      result
    end
  end

  # Once the type and its session are committed together; the type alone is
  # not reported by `MeetingTypes.create_meeting_type/2`.
  defp report_created({:ok, %{meeting_type: meeting_type}}),
    do: Telemetry.changed(:created, meeting_type)

  defp report_created({:error, _reason}), do: :ok

  defp check_bookable_calendar(user_id) do
    bookable =
      user_id
      |> Management.list_active_calendar_integrations()
      |> BookingEligibility.filter_bookable()

    if bookable != [], do: :ok, else: {:error, :no_calendar}
  end

  @doc """
  `meeting_types` as the booking page lists them: the host's regular types
  first, in their own order, then the one-off events by the date they take
  place, soonest first. An event has no place in the order the host drags
  the regular types into, so it would otherwise land wherever its default
  position falls.
  """
  @spec order_for_listing([map()]) :: [map()]
  def order_for_listing(meeting_types) do
    {events, regular} = Enum.split_with(meeting_types, &one_off?/1)
    upcoming = PlannedSessions.upcoming_by_type(events)
    regular ++ Enum.sort_by(events, &first_start(upcoming[&1.id]), &sooner?/2)
  end

  defp first_start([session | _later]), do: session.start_time
  defp first_start([]), do: nil

  defp sooner?(nil, _other), do: false
  defp sooner?(_start, nil), do: true
  defp sooner?(left, right), do: DateTime.compare(left, right) != :gt

  @doc """
  Archives the events none of whose sessions, cancelled ones aside, ends
  after `now`, returning how many. Archiving changes nothing but the flag:
  nobody is told, and nothing on a calendar changes.
  """
  @spec archive_finished(DateTime.t()) :: non_neg_integer()
  def archive_finished(now \\ Clock.utc_now()),
    do: MeetingTypeQueries.archive_finished_one_offs(now)

  @doc """
  Brings the event `meeting_type` back from the archive, for a session being
  planned on it; a type that is no archived event is left as it is. Call it
  inside the transaction that plans the session.

  The calendar the event books into may have been deselected or set to show
  only while it was archived, so it is made to block again first. The caller
  drops the host's cached availability once it has committed, as planning a
  session does anyway.
  """
  @spec reopen(MeetingTypeSchema.t()) :: :ok | {:error, term()}
  def reopen(%{one_off: true} = meeting_type) do
    with {:ok, _promotion} <- BookingCalendar.hold(meeting_type),
         do: MeetingTypeQueries.unarchive_one_off(meeting_type.id)
  end

  def reopen(_regular), do: :ok

  @doc "Whether `meeting_type` was created as a one-off event."
  @spec one_off?(map() | nil) :: boolean()
  def one_off?(%{one_off: true}), do: true
  def one_off?(_meeting_type), do: false

  defp type_attrs(params, existing) do
    name = unique_name(String.trim(params.name), params.starts_at, existing)

    %{
      user_id: params.user_id,
      name: name,
      description: Map.get(params, :description),
      duration_minutes: params.duration_minutes,
      max_participants: params.max_participants,
      fixed_dates: true,
      one_off: true,
      is_active: true,
      slug: unique_slug(name, params.user_id),
      locations: [location(params.location)],
      calendar_integration_id: Map.get(params, :calendar_integration_id),
      target_calendar_id: Map.get(params, :target_calendar_id)
    }
  end

  # The title, else the title with the date, else with the date and a
  # number, each cut so the whole name stays within the schema's limit.
  defp unique_name(name, starts_at, existing) do
    taken = MapSet.new(existing, & &1.name)
    date = Date.to_iso8601(DateTime.to_date(starts_at))

    1
    |> Stream.iterate(&(&1 + 1))
    |> Stream.map(&suffix(date, &1))
    |> then(&Stream.concat([""], &1))
    |> Stream.map(&fit(name, &1))
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  defp suffix(date, 1), do: " · #{date}"
  defp suffix(date, n), do: " · #{date} (#{n})"

  defp fit(name, suffix) do
    room = Constraints.name_length_range().last - TextLength.count(suffix)
    (name |> TextLength.cut(room) |> String.trim_trailing()) <> suffix
  end

  # The host never chose this link, so one they cannot have is replaced
  # rather than refused.
  defp unique_slug(name, user_id) do
    slug = SlugRules.from_name(name)

    if String.length(slug) > SlugRules.max_length(),
      do: Slugs.generate_random_slug(user_id),
      else: Slugs.slug_for_new(user_id, name) || slug
  end

  # The labels are the English defaults, which `LocationSelection` shows in
  # the reader's language.
  defp location({:venue, venue_id}),
    do: %{kind: :in_person, label: "In person", venue_ids: [venue_id], position: 0}

  defp location({:video, integration_id}),
    do: %{
      kind: :video,
      label: "Video call",
      video_integration_ids: [integration_id],
      position: 0
    }
end
