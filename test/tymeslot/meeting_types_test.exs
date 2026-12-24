defmodule Tymeslot.MeetingTypesTest do
  @moduledoc """
  Core CRUD tests for the MeetingTypes context module.
  Focuses on basic create, read, update, delete, toggle, and reorder operations.

  Form-driven creation/update and feature gating live in
  `Tymeslot.MeetingTypesFormTest`.
  """

  use Tymeslot.DataCase, async: false
  @moduletag :meeting_types
  @moduletag sync: [:telemetry, :app_env]

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Availability.Cache
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.Slugs
  alias Tymeslot.Profiles

  setup do
    # When the SaaS app is compiled alongside Core, its config sets the
    # FeatureAccessChecker to one that denies non-paying users. Pin to the
    # Core default so domain-level tests are not affected by SaaS gating.
    setup_config(:tymeslot, feature_access_checker: Tymeslot.Features.DefaultAccessChecker)
    :ok
  end

  # =====================================
  # Retrieving Meeting Types Behaviors
  # =====================================

  describe "when user views their meeting types" do
    test "returns all active meeting types" do
      user = insert(:user)
      active_type = insert(:meeting_type, user: user, is_active: true)
      _inactive_type = insert(:meeting_type, user: user, is_active: false)

      result = MeetingTypes.get_active_meeting_types(user.id)

      assert length(result) == 1
      assert hd(result).id == active_type.id
    end

    # Listing is a pure read: the defaults are seeded once, with the
    # profile, and never re-created.
    test "lists nothing for a host with no meeting types" do
      user = insert(:user)

      assert MeetingTypes.get_active_meeting_types(user.id) == []
    end

    test "a host who deletes every meeting type keeps none" do
      user = insert(:user)
      :ok = MeetingTypes.seed_default_meeting_types(user.id)

      for type <- MeetingTypes.get_all_meeting_types(user.id),
          do: {:ok, _deleted} = MeetingTypes.delete_meeting_type(type)

      assert MeetingTypes.get_active_meeting_types(user.id) == []
      assert MeetingTypes.get_all_meeting_types(user.id) == []
    end

    test "returns all meeting types including inactive ones" do
      user = insert(:user)
      _active_type = insert(:meeting_type, user: user, is_active: true)
      _inactive_type = insert(:meeting_type, user: user, is_active: false)

      result = MeetingTypes.get_all_meeting_types(user.id)

      assert length(result) == 2
    end
  end

  describe "when getting a specific meeting type" do
    test "returns meeting type when it exists for user" do
      user = insert(:user)
      meeting_type = insert(:meeting_type, user: user)

      result = MeetingTypes.get_meeting_type(meeting_type.id, user.id)

      assert result.id == meeting_type.id
      assert result.user_id == user.id
    end

    test "returns nil when meeting type does not exist" do
      user = insert(:user)

      result = MeetingTypes.get_meeting_type(999_999, user.id)

      assert result == nil
    end

    test "returns nil when meeting type belongs to different user" do
      user1 = insert(:user)
      user2 = insert(:user)
      meeting_type = insert(:meeting_type, user: user1)

      result = MeetingTypes.get_meeting_type(meeting_type.id, user2.id)

      assert result == nil
    end
  end

  # =====================================
  # Creating Meeting Types Behaviors
  # =====================================

  describe "when creating a meeting type" do
    test "successfully creates with valid attributes" do
      user = insert(:user)

      attrs = %{
        name: "Quick Chat",
        duration_minutes: 15,
        description: "A brief conversation",
        icon: "hero-bolt",
        is_active: true,
        allow_video: false,
        user_id: user.id
      }

      assert {:ok, meeting_type} = MeetingTypes.create_meeting_type(attrs)

      assert meeting_type.name == "Quick Chat"
      assert meeting_type.duration_minutes == 15
      assert meeting_type.is_active == true
    end

    test "fails with missing required fields" do
      user = insert(:user)

      attrs = %{
        user_id: user.id
        # Missing name and duration_minutes
      }

      result = MeetingTypes.create_meeting_type(attrs)

      assert {:error, changeset} = result
      assert changeset.valid? == false
    end

    test "emits booking-page-published telemetry on first publish for a user with a username" do
      user = insert(:user)
      insert(:profile, user: user, username: "host", booking_theme: "2")

      test_pid = self()

      :telemetry.attach(
        "test-booking-page-published",
        [:tymeslot, :booking_page, :published],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:telemetry, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach("test-booking-page-published") end)

      attrs = %{
        name: "Quick Chat",
        duration_minutes: 15,
        icon: "hero-bolt",
        is_active: true,
        user_id: user.id
      }

      assert {:ok, _meeting_type} = MeetingTypes.create_meeting_type(attrs)

      assert_received {:telemetry, %{count: 1}, %{theme: "2"}}
    end
  end

  # =====================================
  # Publishing via default meeting types
  # =====================================

  describe "seed_default_meeting_types/1" do
    test "seeds one Intro call default, with no booking calendar" do
      user = insert(:user)

      assert :ok = MeetingTypes.seed_default_meeting_types(user.id)

      assert [%{name: "Intro call", duration_minutes: 30}] =
               user.id |> MeetingTypes.get_all_meeting_types() |> Enum.sort_by(& &1.sort_order)

      assert Enum.all?(
               MeetingTypes.get_all_meeting_types(user.id),
               &is_nil(&1.calendar_integration_id)
             )
    end

    test "gives the default an address in every language the app is in" do
      unaddressed =
        Enum.filter(Gettext.known_locales(TymeslotWeb.Gettext), fn locale ->
          user = insert(:user)

          Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
            :ok = MeetingTypes.seed_default_meeting_types(user.id)
          end)

          [type] = MeetingTypes.get_all_meeting_types(user.id)

          MeetingTypes.find_by_slug(user.id, MeetingTypes.effective_slug(type)) == nil or
            MeetingTypes.effective_slug(type) == ""
        end)

      assert "uk" in Gettext.known_locales(TymeslotWeb.Gettext)
      assert unaddressed == []
    end

    test "stores the name and description as looked up in the seeding locale" do
      user = insert(:user)

      Gettext.with_locale(TymeslotWeb.Gettext, "de", fn ->
        :ok = MeetingTypes.seed_default_meeting_types(user.id)

        assert [type] = MeetingTypes.get_all_meeting_types(user.id)
        assert type.name == Gettext.dgettext(TymeslotWeb.Gettext, "meeting_types", "Intro call")

        assert type.description ==
                 Gettext.dgettext(
                   TymeslotWeb.Gettext,
                   "meeting_types",
                   "A short first conversation"
                 )
      end)
    end

    test "seeding again inserts nothing more" do
      user = insert(:user)

      :ok = MeetingTypes.seed_default_meeting_types(user.id)
      :ok = MeetingTypes.seed_default_meeting_types(user.id)

      assert length(MeetingTypes.get_all_meeting_types(user.id)) == 1
    end

    # A new account has no username, so there is no page to publish.
    test "does not publish the booking page" do
      user = insert(:user)
      insert(:profile, user: user, username: nil)

      :ok = MeetingTypes.seed_default_meeting_types(user.id)

      assert Profiles.get_profile(user.id).booking_page_published_at == nil
    end
  end

  # =====================================
  # Activation-triggered publication
  # =====================================

  describe "when an inactive meeting type is activated via toggle_meeting_type_status/2" do
    test "stamps booking_page_published_at for a user with a username" do
      user = insert(:user)
      insert(:profile, user: user, username: "host")
      meeting_type = insert(:meeting_type, user: user, is_active: false)

      assert {:ok, _updated} =
               MeetingTypes.toggle_meeting_type_status(meeting_type, %{is_active: true})

      assert %DateTime{} = Profiles.get_profile(user.id).booking_page_published_at
    end

    test "does not stamp when user has no username" do
      user = insert(:user)
      insert(:profile, user: user, username: nil)
      meeting_type = insert(:meeting_type, user: user, is_active: false)

      assert {:ok, _updated} =
               MeetingTypes.toggle_meeting_type_status(meeting_type, %{is_active: true})

      assert Profiles.get_profile(user.id).booking_page_published_at == nil
    end

    test "publishes nothing when the type is active already" do
      user = insert(:user)
      insert(:profile, user: user, username: "host", booking_page_published_at: nil)
      meeting_type = insert(:meeting_type, user: user, is_active: true)

      assert {:ok, _same} =
               MeetingTypes.toggle_meeting_type_status(meeting_type, %{is_active: true})

      assert Profiles.get_profile(user.id).booking_page_published_at == nil
    end

    test "is a no-op when page is already published" do
      user = insert(:user)
      published_at = ~U[2024-01-01 00:00:00Z]

      insert(:profile,
        user: user,
        username: "host",
        booking_page_published_at: published_at
      )

      meeting_type = insert(:meeting_type, user: user, is_active: false)

      assert {:ok, _updated} =
               MeetingTypes.toggle_meeting_type_status(meeting_type, %{is_active: true})

      assert Profiles.get_profile(user.id).booking_page_published_at == published_at
    end
  end

  # =====================================
  # has_active_meeting_types? Behaviors
  # =====================================

  describe "has_active_meeting_types?/1" do
    test "returns true when the user has an active meeting type" do
      user = insert(:user)
      insert(:meeting_type, user: user, is_active: true)

      assert MeetingTypes.has_active_meeting_types?(user.id) == true
    end

    test "returns false when the user has only an inactive meeting type" do
      user = insert(:user)
      insert(:meeting_type, user: user, is_active: false)

      assert MeetingTypes.has_active_meeting_types?(user.id) == false
    end

    test "returns false when the user has no meeting types" do
      user = insert(:user)

      assert MeetingTypes.has_active_meeting_types?(user.id) == false
    end
  end

  # =====================================
  # Updating Meeting Types Behaviors
  # =====================================

  describe "when updating a meeting type" do
    test "successfully updates existing meeting type" do
      user = insert(:user)
      meeting_type = insert(:meeting_type, user: user, name: "Old Name")

      assert {:ok, updated} = MeetingTypes.update_meeting_type(meeting_type, %{name: "New Name"})

      assert updated.name == "New Name"
    end

    test "can change duration" do
      user = insert(:user)
      meeting_type = insert(:meeting_type, user: user, duration_minutes: 30)

      assert {:ok, updated} =
               MeetingTypes.update_meeting_type(meeting_type, %{duration_minutes: 45})

      assert updated.duration_minutes == 45
    end

    test "keeps the cached calendar events when the edit leaves the fetch window alone" do
      %{key: key, meeting_type: meeting_type} = cache_calendar_events()

      assert {:ok, _renamed} = MeetingTypes.update_meeting_type(meeting_type, %{name: "Renamed"})

      assert {:ok, [:cached]} =
               Cache.get_or_compute_events(key, fn -> {:ok, [:fresh]} end)
    end

    test "drops the cached calendar events when a longer booking window needs more of them" do
      %{key: key, meeting_type: meeting_type} = cache_calendar_events()

      assert {:ok, _longer} =
               MeetingTypes.update_meeting_type(meeting_type, %{advance_booking_days: 180})

      assert {:ok, [:fresh]} =
               Cache.get_or_compute_events(key, fn -> {:ok, [:fresh]} end)
    end
  end

  # An active type can move the fetch window; one that is off cannot.
  describe "the host's cached calendar events" do
    test "are dropped by a type created active and kept by one created off" do
      %{key: key, meeting_type: %{user_id: user_id}} = cache_calendar_events()
      attrs = %{user_id: user_id, duration_minutes: 30, advance_booking_days: 180}

      assert {:ok, _off} =
               attrs
               |> Map.merge(%{name: "Off", is_active: false})
               |> MeetingTypes.create_meeting_type()

      assert {:ok, [:cached]} =
               Cache.get_or_compute_events(key, fn -> {:ok, [:fresh]} end)

      assert {:ok, _on} =
               attrs
               |> Map.merge(%{name: "On", is_active: true})
               |> MeetingTypes.create_meeting_type()

      assert {:ok, [:fresh]} =
               Cache.get_or_compute_events(key, fn -> {:ok, [:fresh]} end)
    end
  end

  defp cache_calendar_events do
    user = insert(:user)
    meeting_type = insert(:meeting_type, user: user, advance_booking_days: nil)
    Cache.clear_all()
    key = Cache.booking_window_events_key(user.id)
    {:ok, [:cached]} = Cache.get_or_compute_events(key, fn -> {:ok, [:cached]} end)
    %{key: key, meeting_type: meeting_type}
  end

  # =====================================
  # Deleting Meeting Types Behaviors
  # =====================================

  describe "when deleting a meeting type" do
    test "successfully deletes meeting type" do
      user = insert(:user)
      meeting_type = insert(:meeting_type, user: user)

      assert {:ok, deleted} = MeetingTypes.delete_meeting_type(meeting_type)

      assert deleted.id == meeting_type.id

      # Verify it's actually deleted
      assert MeetingTypes.get_meeting_type(meeting_type.id, user.id) == nil
    end
  end

  # =====================================
  # List Meeting Types Behaviors
  # =====================================

  describe "when listing meeting types" do
    test "returns all meeting types for user" do
      user = insert(:user)
      _type1 = insert(:meeting_type, user: user, is_active: true)
      _type2 = insert(:meeting_type, user: user, is_active: false)

      result = MeetingTypes.get_all_meeting_types(user.id)

      assert length(result) == 2
    end

    test "lists nothing for a host with no meeting types" do
      user = insert(:user)

      assert MeetingTypes.get_all_meeting_types(user.id) == []
    end
  end

  describe "when reordering meeting types" do
    test "reorders meeting types for a user" do
      user = insert(:user)

      mt1 = insert(:meeting_type, user: user, name: "Meeting A", sort_order: 0)
      mt2 = insert(:meeting_type, user: user, name: "Meeting B", sort_order: 1)
      mt3 = insert(:meeting_type, user: user, name: "Meeting C", sort_order: 2)

      # Reorder: B, C, A
      new_order = [mt2.id, mt3.id, mt1.id]

      assert {:ok, _result} = MeetingTypes.reorder_meeting_types(user.id, new_order)

      # Verify new order
      types = MeetingTypes.get_all_meeting_types(user.id)
      assert Enum.at(types, 0).id == mt2.id
      assert Enum.at(types, 1).id == mt3.id
      assert Enum.at(types, 2).id == mt1.id
    end

    test "does not reorder other users' meeting types" do
      user1 = insert(:user)
      user2 = insert(:user)

      mt1 = insert(:meeting_type, user: user1, name: "User1 First", sort_order: 0)
      mt2 = insert(:meeting_type, user: user1, name: "User1 Second", sort_order: 1)

      # Try to reorder user1's types as user2 — rolls back because IDs don't match
      new_order = [mt2.id, mt1.id]
      assert {:error, :partial_reorder} = MeetingTypes.reorder_meeting_types(user2.id, new_order)

      # Verify user1's types remain unchanged
      types = MeetingTypes.get_all_meeting_types(user1.id)
      assert Enum.at(types, 0).id == mt1.id
      assert Enum.at(types, 1).id == mt2.id
    end

    test "an empty list is a no-op that leaves the user's existing order untouched" do
      user = insert(:user)
      mt1 = insert(:meeting_type, user: user, name: "Alpha", sort_order: 0)
      mt2 = insert(:meeting_type, user: user, name: "Beta", sort_order: 1)

      assert {:ok, []} = MeetingTypes.reorder_meeting_types(user.id, [])

      types = MeetingTypes.get_all_meeting_types(user.id)
      assert Enum.map(types, & &1.id) == [mt1.id, mt2.id]
      assert Enum.map(types, & &1.sort_order) == [0, 1]
    end
  end

  describe "to_slug/1" do
    test "produces empty string for special-character-only names" do
      user = insert(:user)

      # Bypass form validation by inserting directly with a special-char name
      {:ok, mt} =
        MeetingTypes.create_meeting_type(%{
          name: "---",
          duration_minutes: 30,
          user_id: user.id
        })

      assert Slugs.to_slug(mt) == ""
    end
  end
end
