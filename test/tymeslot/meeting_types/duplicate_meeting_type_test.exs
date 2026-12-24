defmodule Tymeslot.MeetingTypes.DuplicateMeetingTypeTest do
  use Tymeslot.DataCase, async: true

  @moduletag :meeting_types

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.ContentTranslations
  alias Tymeslot.CustomFields.FieldDefinition
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.Duplication
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  setup do
    with_scoped_config(:tymeslot, feature_access_checker: Tymeslot.Features.DefaultAccessChecker)
    :ok
  end

  describe "the copied fields" do
    test "account for every field of the schema, so a new one is copied or left out by choice" do
      %{copied: copied, not_copied: not_copied} = Duplication.field_partition()

      assert MapSet.disjoint?(MapSet.new(copied), MapSet.new(not_copied))

      assert Enum.sort(copied ++ not_copied) ==
               Enum.sort(MeetingTypeSchema.__schema__(:fields))
    end
  end

  describe "duplicate_meeting_type/1" do
    test "duplicating a type keeps email verification" do
      source = insert(:meeting_type, user: insert(:user), requires_email_verification: true)

      assert {:ok, copy} = MeetingTypes.duplicate_meeting_type(source)
      assert copy.requires_email_verification == true
    end

    test "duplicating a package keeps it a package" do
      user = insert(:user)

      source =
        insert(:meeting_type,
          user: user,
          fixed_dates: true,
          max_participants: 5,
          series_mode: :package,
          locations: [in_person_location([insert(:venue, user: user)])]
        )

      assert {:ok, copy} = MeetingTypes.duplicate_meeting_type(source)
      assert copy.series_mode == :package
      assert copy.fixed_dates
      assert copy.max_participants == 5
    end

    test "copies the settings under a (copy) name, switched off" do
      user = insert(:user)
      schedule_profile = insert(:profile, user: user)
      schedule = insert(:availability_schedule, profile: schedule_profile)

      source =
        insert(:meeting_type,
          user: user,
          name: "Strategy Session",
          description: "An hour on the plan",
          duration_minutes: 60,
          extra_lengths_minutes: [30],
          icon: "hero-rocket-launch",
          availability_schedule: schedule,
          reminder_config: [%{"value" => 1, "unit" => "hours"}],
          max_bookings_per_day: 3,
          buffer_before_minutes: 25,
          buffer_after_minutes: 5,
          min_advance_hours: 12,
          advance_booking_days: 30,
          requires_approval: true,
          approval_window_hours: 24,
          locations: [in_person_location([])],
          custom_fields: [
            %FieldDefinition{id: "company", type: "short_text", label: "Company", position: 0}
          ]
        )

      assert {:ok, copy} = MeetingTypes.duplicate_meeting_type(source)

      assert copy.id != source.id
      assert copy.name == "Strategy Session (copy)"
      assert copy.is_active == false
      assert copy.description == "An hour on the plan"
      assert copy.duration_minutes == 60
      assert copy.extra_lengths_minutes == [30]
      assert copy.icon == "hero-rocket-launch"
      assert copy.availability_schedule_id == schedule.id
      assert copy.reminder_config == [%{"value" => 1, "unit" => "hours"}]
      assert copy.max_bookings_per_day == 3
      assert copy.buffer_before_minutes == 25
      assert copy.buffer_after_minutes == 5
      assert copy.min_advance_hours == 12
      assert copy.advance_booking_days == 30
      assert copy.requires_approval == true
      assert copy.approval_window_hours == 24
      assert [%{kind: :in_person}] = copy.locations
      assert [%{id: "company", label: "Company"}] = copy.custom_fields

      # The source is untouched.
      reloaded = MeetingTypes.get_meeting_type(source.id, user.id)
      assert reloaded.name == "Strategy Session"
      assert reloaded.is_active == true
    end

    test "derives the video settings from the copied video location" do
      user = insert(:user)
      integration = insert(:video_integration, user: user, is_active: true)

      source =
        insert(:meeting_type,
          user: user,
          allow_video: true,
          video_integration: integration,
          locations: [video_location(integration)]
        )

      assert {:ok, copy} = MeetingTypes.duplicate_meeting_type(source)
      assert copy.allow_video == true
      assert copy.video_integration_id == integration.id
      assert [%{kind: :video, video_integration_ids: [id]}] = copy.locations
      assert id == integration.id
    end

    test "refuses a copy whose video provider has since been disconnected" do
      user = insert(:user)
      integration = insert(:video_integration, user: user, is_active: false)

      source =
        insert(:meeting_type,
          user: user,
          allow_video: true,
          video_integration: integration,
          locations: [video_location(integration)]
        )

      assert {:error, _reason} = MeetingTypes.duplicate_meeting_type(source)
      assert length(MeetingTypes.get_all_meeting_types(user.id)) == 1
    end

    test "keeps the translations, the name's reading as outdated" do
      user = insert(:user)

      source =
        insert(:meeting_type,
          user: user,
          name: "Intro call",
          description: "Thirty minutes to get to know each other",
          custom_fields: [
            %FieldDefinition{id: "company", type: "short_text", label: "Company", position: 0}
          ],
          translations: %{
            "de" => %{
              "name" => %{"text" => "Erstgespräch", "source" => :erlang.phash2("Intro call")},
              "description" => %{
                "text" => "Dreißig Minuten zum Kennenlernen",
                "source" => :erlang.phash2("Thirty minutes to get to know each other")
              },
              "custom_fields/company/label" => %{
                "text" => "Firma",
                "source" => :erlang.phash2("Company")
              }
            }
          }
        )

      assert {:ok, copy} = MeetingTypes.duplicate_meeting_type(source)

      reloaded = MeetingTypes.get_meeting_type(copy.id, user.id)
      assert reloaded.translations == source.translations
      assert ContentTranslations.status(reloaded, "name", "de") == :outdated
      assert ContentTranslations.status(reloaded, "description", "de") == :translated

      assert ContentTranslations.status(reloaded, "custom_fields/company/label", "de") ==
               :translated
    end

    test "leaves out translations the copy has no text or language for" do
      user = insert(:user)
      kept = %{"text" => "Erstgespräch", "source" => :erlang.phash2("Intro call")}

      source =
        :meeting_type
        |> insert(user: user, name: "Intro call")
        # Stored before the question went, and in a language since dropped.
        |> Changeset.change(
          translations: %{
            "de" => %{
              "name" => kept,
              "custom_fields/gone/label" => %{"text" => "Weg", "source" => 1}
            },
            "xx" => %{"name" => %{"text" => "Xx", "source" => 1}}
          }
        )
        |> Repo.update!()

      assert {:ok, copy} = MeetingTypes.duplicate_meeting_type(source)

      assert MeetingTypes.get_meeting_type(copy.id, user.id).translations == %{
               "de" => %{"name" => kept}
             }
    end

    test "a meeting type created with translations among its attributes stores none" do
      user = insert(:user)

      assert {:ok, created} =
               MeetingTypes.create_meeting_type(%{
                 user_id: user.id,
                 name: "Intro call",
                 duration_minutes: 30,
                 translations: %{"de" => %{"name" => %{"text" => "Unchecked", "source" => 1}}}
               })

      assert MeetingTypes.get_meeting_type(created.id, user.id).translations == %{}
    end

    test "picks the next free name when a copy already exists" do
      user = insert(:user)
      source = insert(:meeting_type, user: user, name: "Intro")
      insert(:meeting_type, user: user, name: "Intro (copy)")

      assert {:ok, copy} = MeetingTypes.duplicate_meeting_type(source)
      assert copy.name == "Intro (copy) 2"
    end

    test "shortens a long source name so the copy stays within the limit" do
      user = insert(:user)
      long_name = String.duplicate("a", 100)
      source = insert(:meeting_type, user: user, name: long_name)

      assert {:ok, copy} = MeetingTypes.duplicate_meeting_type(source)
      assert String.length(copy.name) == 100
      assert String.ends_with?(copy.name, " (copy)")
    end

    test "shortens an emoji-heavy source name to the codepoints a name may have" do
      name = "Family call " <> String.duplicate("👨‍👩‍👧‍👦", 12)
      source = insert(:meeting_type, user: insert(:user), name: name)

      assert {:ok, copy} = MeetingTypes.duplicate_meeting_type(source)
      assert copy.name == "Family call " <> String.duplicate("👨‍👩‍👧‍👦", 11) <> " (copy)"
    end

    test "drops a private type's custom slug, so its secret link reaches the source alone" do
      user = insert(:user)
      source = insert(:meeting_type, user: user, name: "VIP", is_private: true, slug: "x7k2q9")

      assert {:ok, copy} = MeetingTypes.duplicate_meeting_type(source)
      assert copy.slug == nil
      assert copy.is_private == true
      assert MeetingTypes.effective_slug(copy) == "vip-copy"
    end

    test "gives the copy a link of its own when another type has the one its name gives" do
      user = insert(:user)
      call = insert(:meeting_type, user: user, name: "Дзвінок 30", slug: "call")
      meeting = insert(:meeting_type, user: user, name: "Зустріч 30", slug: "meeting")

      assert {:ok, first} = MeetingTypes.duplicate_meeting_type(call)
      assert {:ok, second} = MeetingTypes.duplicate_meeting_type(meeting)

      assert MeetingTypes.effective_slug(first) == "30-copy"
      assert second.name == "Зустріч 30 (copy)"
      assert second.slug =~ ~r/\A[a-z2-7]{13}\z/
    end

    test "gives the copy a link of its own when a booking page has the one its name gives" do
      user = insert(:user)
      insert(:booking_page, profile: insert(:profile, user: user), slug: "vip-copy")
      source = insert(:meeting_type, user: user, name: "VIP")

      assert {:ok, copy} = MeetingTypes.duplicate_meeting_type(source)
      assert copy.slug =~ ~r/\A[a-z2-7]{13}\z/
    end

    test "refuses a copy of a feature the owner's plan no longer includes" do
      with_scoped_config(:tymeslot, feature_access_checker: __MODULE__.DenyAccessChecker)
      user = insert(:user)

      source =
        insert(:meeting_type,
          user: user,
          custom_fields: [
            %FieldDefinition{id: "company", type: "short_text", label: "Company", position: 0}
          ]
        )

      assert {:error, :custom_questions_not_allowed} = MeetingTypes.duplicate_meeting_type(source)
      assert length(MeetingTypes.get_all_meeting_types(user.id)) == 1
    end
  end

  defmodule DenyAccessChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :custom_questions_allowed), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end
end
