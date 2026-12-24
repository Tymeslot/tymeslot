defmodule Tymeslot.MeetingTypes.OneOffEventsTest do
  @moduledoc """
  One-off events created in one step: a fixed-date group type with a single
  planned session, stored together or not at all.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :meeting_types

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.OneOffEvents
  alias Tymeslot.Repo
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks

  setup do
    TestMocks.setup_all_mocks()
    user = insert(:user)
    profile = insert(:profile, user: user, timezone: "Etc/UTC")
    insert(:calendar_integration, user: user, is_active: true)
    venue = insert(:venue, user: user, name: "Main Hall")
    %{user: user, profile: profile, venue: venue}
  end

  defp starts_at(days \\ 10),
    do: Date.utc_today() |> Date.add(days) |> DateTime.new!(~T[18:00:00], "Etc/UTC")

  defp params(ctx, overrides \\ %{}) do
    Map.merge(
      %{
        user_id: ctx.user.id,
        name: "Introduction to X",
        starts_at: starts_at(),
        duration_minutes: 90,
        max_participants: 20,
        location: {:venue, ctx.venue.id},
        registration_closes_at: DateTime.add(starts_at(), -86_400)
      },
      overrides
    )
  end

  test "creates a one-off fixed-date group type with its one session", ctx do
    assert {:ok, %{meeting_type: type, session: session}} = OneOffEvents.create(params(ctx))

    assert %MeetingTypeSchema{
             one_off: true,
             fixed_dates: true,
             max_participants: 20,
             duration_minutes: 90,
             is_active: true,
             slug: "introduction-to-x"
           } = type

    assert [%{kind: :in_person, venue_ids: [venue_id]}] = type.locations
    assert venue_id == ctx.venue.id

    assert session.planned
    assert session.meeting_type_id == type.id
    assert session.start_time == starts_at()
    assert session.registration_closes_at == DateTime.add(starts_at(), -86_400)
    assert [_one] = PlannedSessions.list(type)
  end

  test "names a repeat of an existing title by its date, with a link of its own", ctx do
    {:ok, %{meeting_type: first}} = OneOffEvents.create(params(ctx))

    assert {:ok, %{meeting_type: second}} =
             OneOffEvents.create(params(ctx, %{starts_at: starts_at(40)}))

    assert second.name == "Introduction to X · #{Date.to_iso8601(Date.add(Date.utc_today(), 40))}"
    assert second.slug != first.slug
  end

  test "links a Cyrillic title by its transliteration, and a repeat by a random link", ctx do
    title = %{name: "Знайомство з йогою"}
    assert {:ok, %{meeting_type: first}} = OneOffEvents.create(params(ctx, title))
    assert first.slug == "znaiomstvo-z-yohoiu"

    # Named otherwise, spelt the same.
    title = %{name: "Знайомство з йогою!", starts_at: starts_at(40)}
    assert {:ok, %{meeting_type: second}} = OneOffEvents.create(params(ctx, title))
    assert second.slug =~ ~r/^[a-z2-7]{13}$/
  end

  test "gives a title whose link is reserved a random one", ctx do
    assert {:ok, %{meeting_type: type}} = OneOffEvents.create(params(ctx, %{name: "Thank you"}))

    assert type.name == "Thank you"
    assert type.slug =~ ~r/^[a-z2-7]{13}$/
  end

  test "gives a title whose link is one of the host's booking pages a random one", ctx do
    insert(:booking_page, profile: ctx.profile, slug: "workshops")

    assert {:ok, %{meeting_type: type}} = OneOffEvents.create(params(ctx, %{name: "Workshops"}))

    assert type.name == "Workshops"
    assert type.slug =~ ~r/^[a-z2-7]{13}$/
  end

  test "keeps the title's link when only another host's booking page has it", ctx do
    insert(:booking_page, profile: insert(:profile, user: insert(:user)), slug: "workshops")

    assert {:ok, %{meeting_type: %{slug: "workshops"}}} =
             OneOffEvents.create(params(ctx, %{name: "Workshops"}))
  end

  test "numbers a title repeated on the same date, and keeps a long title within the limit",
       ctx do
    morning = DateTime.new!(Date.add(Date.utc_today(), 40), ~T[09:00:00], "Etc/UTC")
    evening = DateTime.new!(Date.add(Date.utc_today(), 40), ~T[18:00:00], "Etc/UTC")
    date = Date.to_iso8601(DateTime.to_date(morning))
    long = String.duplicate("a", 100)

    {:ok, _first} = OneOffEvents.create(params(ctx, %{name: long, registration_closes_at: nil}))

    assert {:ok, %{meeting_type: second}} =
             OneOffEvents.create(
               params(ctx, %{name: long, starts_at: morning, registration_closes_at: nil})
             )

    assert {:ok, %{meeting_type: third}} =
             OneOffEvents.create(
               params(ctx, %{name: long, starts_at: evening, registration_closes_at: nil})
             )

    assert String.ends_with?(second.name, " · #{date}")
    assert String.ends_with?(third.name, " · #{date} (2)")
    assert String.length(second.name) == 100
    assert String.length(third.name) == 100
  end

  test "keeps a dated emoji-heavy title within the codepoints a name may have", ctx do
    name = "Workshop " <> String.duplicate("👨‍👩‍👧‍👦", 13)
    starts_at = starts_at(40)
    overrides = %{name: name, starts_at: starts_at, registration_closes_at: nil}

    {:ok, _first} = OneOffEvents.create(params(ctx, %{name: name, registration_closes_at: nil}))

    assert {:ok, %{meeting_type: second}} = OneOffEvents.create(params(ctx, overrides))

    assert second.name ==
             "Workshop " <>
               String.duplicate("👨‍👩‍👧‍👦", 11) <>
               " · #{Date.to_iso8601(DateTime.to_date(starts_at))}"
  end

  test "stores nothing when the session cannot be planned", ctx do
    past = DateTime.add(DateTime.utc_now(), -3600)

    assert {:error, :start_in_past} =
             OneOffEvents.create(params(ctx, %{starts_at: past, registration_closes_at: nil}))

    assert Repo.all(MeetingTypeSchema) == []
    assert Repo.all(MeetingSchema) == []
  end

  test "refuses a host without a calendar people can book through", ctx do
    Repo.delete_all(CalendarIntegrationSchema)

    assert {:error, :no_calendar} = OneOffEvents.create(params(ctx))
    assert Repo.all(MeetingTypeSchema) == []
  end

  test "refuses a venue of another host", ctx do
    other_venue = insert(:venue, user: insert(:user))

    assert {:error, _reason} =
             OneOffEvents.create(params(ctx, %{location: {:venue, other_venue.id}}))

    assert Repo.all(MeetingTypeSchema) == []
  end

  describe "once an event is over" do
    defp after_session(days), do: DateTime.add(starts_at(days), 2 * 3600)

    defp archived?(type), do: Repo.get!(MeetingTypeSchema, type.id).is_archived

    test "it is archived, while a regular type and an upcoming event are not", ctx do
      {:ok, %{meeting_type: over}} = OneOffEvents.create(params(ctx))

      {:ok, %{meeting_type: upcoming}} =
        OneOffEvents.create(
          params(ctx, %{name: "Later", starts_at: starts_at(40), registration_closes_at: nil})
        )

      regular = insert(:meeting_type, user: ctx.user)

      assert OneOffEvents.archive_finished(after_session(10)) == 1

      assert archived?(over)
      refute archived?(upcoming)
      refute archived?(regular)
    end

    test "it is not archived while its session is still running", ctx do
      {:ok, %{meeting_type: type}} = OneOffEvents.create(params(ctx))

      assert OneOffEvents.archive_finished(DateTime.add(starts_at(), 3600)) == 0
      refute archived?(type)
    end

    test "archiving sends nothing and schedules nothing", ctx do
      {:ok, %{meeting_type: type}} = OneOffEvents.create(params(ctx))
      jobs = all_enqueued()

      assert OneOffEvents.archive_finished(after_session(10)) == 1

      assert archived?(type)
      assert all_enqueued() == jobs
      refute_received {:email, _email}
    end

    test "it no longer counts towards the host's total of meeting types", ctx do
      with_scoped_config(:tymeslot, :account_totals, meeting_types: 1)
      {:ok, %{meeting_type: _event}} = OneOffEvents.create(params(ctx))
      new_type = %{name: "Strategy Session", duration_minutes: 30, user_id: ctx.user.id}

      assert MeetingTypes.create_meeting_type(new_type) ==
               {:error, {:total_reached, :meeting_types}}

      OneOffEvents.archive_finished(after_session(10))

      assert {:ok, _type} = MeetingTypes.create_meeting_type(new_type)
    end

    test "a session planned on it again brings it back, bookable", ctx do
      {:ok, %{meeting_type: type}} = OneOffEvents.create(params(ctx))
      OneOffEvents.archive_finished(after_session(10))
      assert archived?(type)

      assert {:ok, _session} = PlannedSessions.add(type, ctx.user.id, starts_at(20))

      refute archived?(type)
      assert type.id in Enum.map(MeetingTypes.get_bookable_meeting_types(ctx.user.id), & &1.id)
    end
  end

  test "the booking page lists the regular types first, then the events by date", ctx do
    regular = insert(:meeting_type, user: ctx.user, name: "Strategy Session", sort_order: 5)

    {:ok, %{meeting_type: later}} =
      OneOffEvents.create(
        params(ctx, %{name: "Later event", starts_at: starts_at(30), registration_closes_at: nil})
      )

    {:ok, %{meeting_type: sooner}} =
      OneOffEvents.create(
        params(ctx, %{name: "Sooner event", starts_at: starts_at(5), registration_closes_at: nil})
      )

    listed = ctx.user.id |> MeetingTypes.get_public_meeting_types() |> Enum.map(& &1.id)

    assert Enum.take(listed, -3) == [regular.id, sooner.id, later.id]
  end

  # In opposite orders, a type saved while an event is created could deadlock.
  test "locks addresses before the schedule, as saving a meeting type does", ctx do
    address = 715_003
    schedule = 715_001

    {{:ok, _event}, creating} = with_locks(fn -> OneOffEvents.create(params(ctx)) end)
    assert creating == [address, schedule]

    type =
      insert(:meeting_type,
        user: ctx.user,
        name: "Yoga",
        max_participants: 5,
        locations: [in_person_location([ctx.venue])]
      )

    changes = %{name: "Pilates", max_participants: 6}

    {{:ok, _type}, saving} = with_locks(fn -> MeetingTypes.update_meeting_type(type, changes) end)
    assert saving == creating
  end

  # The classes of the advisory locks `fun` takes, in order, each once.
  defp with_locks(fun) do
    ref = TelemetryCapture.attach([[:tymeslot, :repo, :query]])
    result = fun.()
    {result, ref |> lock_classes() |> Enum.uniq()}
  end

  defp lock_classes(ref) do
    receive do
      {[:tymeslot, :repo, :query], ^ref, _measurements,
       %{query: "SELECT pg_advisory_xact_lock($1, $2)", params: [class, _key]}} ->
        [class | lock_classes(ref)]

      {[:tymeslot, :repo, :query], ^ref, _measurements, _metadata} ->
        lock_classes(ref)
    after
      0 -> []
    end
  end
end
