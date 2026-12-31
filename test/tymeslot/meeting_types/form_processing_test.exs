defmodule Tymeslot.MeetingTypes.FormProcessingTest do
  @moduledoc """
  Tests for form-based meeting type creation and updates.
  Focuses on validation of video integrations, calendar integrations,
  CalDAV paths, reminder configs, and other form-specific logic.
  """

  use Tymeslot.DataCase, async: true
  @moduletag :meeting_types

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.FormMapper

  setup do
    # Pin the access checker to Core's default and enable meeting payments so
    # that paid-meeting-type tests represent a host with full access. Without
    # this, SaaS config (when compiled alongside Core) would override the
    # checker and gate these tests behind a subscription check.
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )
  end

  # =====================================
  # Creating Meeting Types from Form
  # =====================================

  describe "the form mapper" do
    test "the form mapper reads the toggle" do
      params = %{"name" => "Chat", "duration" => "30"}

      assert {:ok, on} =
               FormMapper.build_attrs(
                 Map.put(params, "requires_email_verification", "true"),
                 personal_ui_state(),
                 "usd"
               )

      assert on.requires_email_verification == true

      assert {:ok, off} = FormMapper.build_attrs(params, personal_ui_state(), "usd")
      assert off.requires_email_verification == false
    end
  end

  describe "an optional number that is not a whole number" do
    for field <- ~w(max_bookings_per_day min_advance_hours last_spots_threshold
                    max_guests_per_booking) do
      test "is refused for #{field}, keeping the stored one" do
        field = String.to_existing_atom(unquote(field))
        meeting_type = insert(:meeting_type, [{:user, insert(:user)}, {field, 5}])

        params = %{"name" => "Chat", "duration" => "30", unquote(field) => "2.5"}

        assert {:error, %Ecto.Changeset{} = changeset} =
                 MeetingTypes.update_meeting_type_from_form(
                   meeting_type,
                   params,
                   personal_ui_state()
                 )

        assert Keyword.keys(changeset.errors) == [field]
        assert Map.fetch!(Repo.reload!(meeting_type), field) == 5
      end
    end
  end

  describe "when creating meeting type from form" do
    test "creates in-person meeting type" do
      user = insert(:user)

      form_params = %{
        "name" => "Consultation",
        "duration" => "60",
        "description" => "One hour consultation",
        "is_active" => "true"
      }

      ui_state = %{
        meeting_mode: "in_person",
        selected_icon: "hero-clock",
        selected_video_integration_id: nil
      }

      assert {:ok, meeting_type} =
               MeetingTypes.create_meeting_type_from_form(user.id, form_params, ui_state)

      assert meeting_type.name == "Consultation"
      assert meeting_type.duration_minutes == 60
      assert meeting_type.allow_video == false
    end

    test "fails when a video location names no integration" do
      user = insert(:user)

      form_params = %{
        "name" => "Video Call",
        "duration" => "30",
        "description" => "Video meeting",
        "is_active" => "true",
        "locations" => [
          %{"kind" => "video", "label" => "Zoom", "position" => "0"}
        ]
      }

      result =
        MeetingTypes.create_meeting_type_from_form(user.id, form_params, %{
          selected_icon: "hero-phone"
        })

      assert {:error, :invalid_location} = result
    end

    test "creates video meeting type with valid video integration" do
      user = insert(:user)
      video_integration = insert(:video_integration, user: user, is_active: true)

      form_params = %{
        "name" => "Video Consultation",
        "duration" => "45",
        "description" => "Video consultation session",
        "is_active" => "true",
        "locations" => [
          %{
            "kind" => "video",
            "label" => "Zoom",
            "video_integration_ids" => [to_string(video_integration.id)],
            "position" => "0"
          }
        ]
      }

      assert {:ok, meeting_type} =
               MeetingTypes.create_meeting_type_from_form(user.id, form_params, %{
                 selected_icon: "hero-phone"
               })

      assert meeting_type.name == "Video Consultation"
      assert [%{kind: :video, label: "Zoom"}] = meeting_type.locations
      # `allow_video` / `video_integration_id` are projected from the list.
      assert meeting_type.allow_video == true
      assert meeting_type.video_integration_id == video_integration.id
    end

    test "fails when calendar integration does not belong to user" do
      user = insert(:user)
      other_user = insert(:user)

      other_calendar = insert(:calendar_integration, user: other_user)

      form_params = %{
        "name" => "Calendar Meeting",
        "duration" => "30",
        "description" => "Calendar scoped meeting",
        "is_active" => "true",
        "calendar_integration_id" => other_calendar.id,
        "target_calendar_id" => "cal-1"
      }

      ui_state = %{
        meeting_mode: "in_person",
        selected_icon: "hero-clock",
        selected_video_integration_id: nil
      }

      assert {:error, :calendar_integration_invalid} =
               MeetingTypes.create_meeting_type_from_form(user.id, form_params, ui_state)
    end

    test "fails when target calendar is not in the integration calendar list" do
      user = insert(:user)

      calendar_integration =
        insert(:calendar_integration,
          user: user,
          calendar_list: [%{"id" => "cal-1", "name" => "Primary", "selected" => true}]
        )

      form_params = %{
        "name" => "Calendar Meeting",
        "duration" => "30",
        "description" => "Calendar scoped meeting",
        "is_active" => "true",
        "calendar_integration_id" => calendar_integration.id,
        "target_calendar_id" => "cal-2"
      }

      ui_state = %{
        meeting_mode: "in_person",
        selected_icon: "hero-clock",
        selected_video_integration_id: nil
      }

      assert {:error, :target_calendar_invalid} =
               MeetingTypes.create_meeting_type_from_form(user.id, form_params, ui_state)
    end

    test "fails when reminder config is invalid" do
      user = insert(:user)

      form_params = %{
        "name" => "Reminder Test",
        "duration" => "30",
        "description" => "Invalid reminder config",
        "is_active" => "true",
        "reminder_config" => [
          %{"value" => "10", "unit" => "weeks"}
        ]
      }

      ui_state = %{
        meeting_mode: "in_person",
        selected_icon: "hero-clock",
        selected_video_integration_id: nil
      }

      assert {:error, :invalid_reminder_config} =
               MeetingTypes.create_meeting_type_from_form(user.id, form_params, ui_state)
    end

    test "successfully creates with CalDAV calendar containing @ symbol and slashes" do
      user = insert(:user)

      # CalDAV paths often contain @ symbols (email) and slashes
      caldav_path = "/dav/#{user.email}/Calendar/"

      calendar_integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          is_active: true,
          calendar_list: [
            %{
              "id" => caldav_path,
              "name" => "Calendar",
              "selected" => true
            }
          ]
        )

      form_params = %{
        "name" => "CalDAV Meeting",
        "duration" => "30",
        "description" => "Meeting with CalDAV calendar",
        "is_active" => "true",
        "calendar_integration_id" => calendar_integration.id,
        "target_calendar_id" => caldav_path
      }

      ui_state = %{
        meeting_mode: "personal",
        selected_icon: "hero-clock",
        selected_video_integration_id: nil
      }

      assert {:ok, meeting_type} =
               MeetingTypes.create_meeting_type_from_form(user.id, form_params, ui_state)

      # Verify CalDAV path is preserved exactly
      assert meeting_type.target_calendar_id == caldav_path
      assert meeting_type.calendar_integration_id == calendar_integration.id
    end

    test "successfully creates with Nextcloud CalDAV path format" do
      user = insert(:user)

      # Nextcloud uses a different path format
      nextcloud_path = "/remote.php/dav/calendars/#{user.email}/personal/"

      calendar_integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          is_active: true,
          calendar_list: [
            %{
              "id" => nextcloud_path,
              "name" => "Personal",
              "selected" => true
            }
          ]
        )

      form_params = %{
        "name" => "Nextcloud Meeting",
        "duration" => "45",
        "description" => "Meeting with Nextcloud calendar",
        "is_active" => "true",
        "calendar_integration_id" => calendar_integration.id,
        "target_calendar_id" => nextcloud_path
      }

      ui_state = %{
        meeting_mode: "personal",
        selected_icon: "hero-bolt",
        selected_video_integration_id: nil
      }

      assert {:ok, meeting_type} =
               MeetingTypes.create_meeting_type_from_form(user.id, form_params, ui_state)

      assert meeting_type.target_calendar_id == nextcloud_path
    end

    test "validates target calendar when ID is percent-encoded in calendar_list" do
      user = insert(:user)

      # Zimbra-style: server returns percent-encoded href
      encoded_id = "/dav/user%40example.org/Calendar"

      calendar_integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          is_active: true,
          calendar_list: [
            %{"id" => encoded_id, "name" => "Calendar", "selected" => true}
          ]
        )

      form_params = %{
        "name" => "Zimbra Meeting",
        "duration" => "30",
        "description" => "Test percent-encoded calendar ID",
        "is_active" => "true",
        "calendar_integration_id" => calendar_integration.id,
        "target_calendar_id" => encoded_id
      }

      ui_state = %{
        meeting_mode: "personal",
        selected_icon: "hero-clock",
        selected_video_integration_id: nil
      }

      assert {:ok, meeting_type} =
               MeetingTypes.create_meeting_type_from_form(user.id, form_params, ui_state)

      assert meeting_type.target_calendar_id == encoded_id
    end

    test "validates target calendar when encoding differs between stored ID and target" do
      user = insert(:user)

      # calendar_list stores encoded form, target uses decoded form
      encoded_id = "/dav/user%40example.org/Calendar"
      decoded_id = "/dav/user@example.org/Calendar"

      calendar_integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          is_active: true,
          calendar_list: [
            %{"id" => encoded_id, "name" => "Calendar", "selected" => true}
          ]
        )

      form_params = %{
        "name" => "Encoding Mismatch Meeting",
        "duration" => "30",
        "description" => "Target uses decoded form",
        "is_active" => "true",
        "calendar_integration_id" => calendar_integration.id,
        "target_calendar_id" => decoded_id
      }

      ui_state = %{
        meeting_mode: "personal",
        selected_icon: "hero-clock",
        selected_video_integration_id: nil
      }

      assert {:ok, meeting_type} =
               MeetingTypes.create_meeting_type_from_form(user.id, form_params, ui_state)

      assert meeting_type.target_calendar_id == decoded_id
    end
  end

  # =====================================
  # Paid Meeting Types from Form
  # =====================================

  describe "when creating a paid meeting type from form" do
    test "creates a paid meeting type when the host has Stripe charges enabled" do
      user = insert(:user)
      insert(:connect_account, user: user, charges_enabled: true, default_currency: "usd")

      form_params = paid_form_params(%{"price" => "20.00"})

      assert {:ok, meeting_type} =
               MeetingTypes.create_meeting_type_from_form(
                 user.id,
                 form_params,
                 personal_ui_state()
               )

      assert meeting_type.payment_required == true
      # 20.00 USD in major units must persist as integer cents.
      assert meeting_type.price_cents == 2000
    end

    test "converts a fractional major-unit price into integer cents" do
      user = insert(:user)
      insert(:connect_account, user: user, charges_enabled: true, default_currency: "usd")

      form_params = paid_form_params(%{"price" => "12.34"})

      assert {:ok, meeting_type} =
               MeetingTypes.create_meeting_type_from_form(
                 user.id,
                 form_params,
                 personal_ui_state()
               )

      assert meeting_type.price_cents == 1234
    end

    test "rejects a paid meeting type when Stripe is not connected" do
      user = insert(:user)

      form_params = paid_form_params(%{"price" => "20.00"})

      assert {:error, changeset} =
               MeetingTypes.create_meeting_type_from_form(
                 user.id,
                 form_params,
                 personal_ui_state()
               )

      assert "Stripe must be connected" in errors_on(changeset).payment_required
    end

    test "rejects a paid meeting type priced below the currency minimum" do
      user = insert(:user)
      insert(:connect_account, user: user, charges_enabled: true, default_currency: "usd")

      # USD minimum is 50 cents; 0.10 -> 10 cents is below it.
      form_params = paid_form_params(%{"price" => "0.10"})

      assert {:error, changeset} =
               MeetingTypes.create_meeting_type_from_form(
                 user.id,
                 form_params,
                 personal_ui_state()
               )

      assert "must be at least $0.50" in errors_on(changeset).price_cents
    end

    test "uses the host's connect-account currency minimum, not the default" do
      user = insert(:user)
      # CZK minimum is 1500 cents; a 100-cent price must be rejected.
      insert(:connect_account, user: user, charges_enabled: true, default_currency: "czk")

      form_params = paid_form_params(%{"price" => "1.00"})

      assert {:error, changeset} =
               MeetingTypes.create_meeting_type_from_form(
                 user.id,
                 form_params,
                 personal_ui_state()
               )

      assert "must be at least CZK 15.00" in errors_on(changeset).price_cents
    end

    test "rejects an unparseable price" do
      user = insert(:user)
      insert(:connect_account, user: user, charges_enabled: true, default_currency: "usd")

      form_params = paid_form_params(%{"price" => "abc"})

      assert {:error, :invalid_price} =
               MeetingTypes.create_meeting_type_from_form(
                 user.id,
                 form_params,
                 personal_ui_state()
               )
    end

    test "rejects a negative price" do
      user = insert(:user)
      insert(:connect_account, user: user, charges_enabled: true, default_currency: "usd")

      assert {:error, :invalid_price} =
               MeetingTypes.create_meeting_type_from_form(
                 user.id,
                 paid_form_params(%{"price" => "-5.00"}),
                 personal_ui_state()
               )
    end

    test "rejects a price with sub-cent precision instead of rounding it" do
      user = insert(:user)
      insert(:connect_account, user: user, charges_enabled: true, default_currency: "usd")

      assert {:error, :invalid_price} =
               MeetingTypes.create_meeting_type_from_form(
                 user.id,
                 paid_form_params(%{"price" => "10.005"}),
                 personal_ui_state()
               )
    end

    test "reads a decimal comma, and rejects a thousands separator" do
      user = insert(:user)
      insert(:connect_account, user: user, charges_enabled: true, default_currency: "eur")

      assert {:ok, meeting_type} =
               MeetingTypes.create_meeting_type_from_form(
                 user.id,
                 paid_form_params(%{"price" => "10,50"}),
                 personal_ui_state()
               )

      assert meeting_type.price_cents == 1050

      assert {:error, :invalid_price} =
               MeetingTypes.create_meeting_type_from_form(
                 user.id,
                 paid_form_params(%{"name" => "Thousand", "price" => "1,000"}),
                 personal_ui_state()
               )
    end

    test "ignores any submitted price when payment is not required" do
      user = insert(:user)

      form_params =
        paid_form_params(%{"payment_required" => "false", "price" => "20.00"})

      assert {:ok, meeting_type} =
               MeetingTypes.create_meeting_type_from_form(
                 user.id,
                 form_params,
                 personal_ui_state()
               )

      assert meeting_type.payment_required == false
      assert meeting_type.price_cents == nil
    end
  end

  describe "when updating a meeting type to be paid" do
    test "marks an existing free meeting type as paid" do
      user = insert(:user)
      insert(:connect_account, user: user, charges_enabled: true, default_currency: "usd")
      meeting_type = insert(:meeting_type, user: user, payment_required: false, price_cents: nil)

      form_params =
        paid_form_params(%{
          "name" => meeting_type.name,
          "duration" => to_string(meeting_type.duration_minutes),
          "price" => "15.00"
        })

      assert {:ok, updated} =
               MeetingTypes.update_meeting_type_from_form(
                 meeting_type,
                 form_params,
                 personal_ui_state()
               )

      assert updated.payment_required == true
      assert updated.price_cents == 1500
    end
  end

  defp paid_form_params(overrides) do
    Map.merge(
      %{
        "name" => "Paid Consultation",
        "duration" => "30",
        "description" => "A paid session",
        "is_active" => "true",
        "payment_required" => "true"
      },
      overrides
    )
  end

  defp personal_ui_state do
    %{
      meeting_mode: "personal",
      selected_icon: "hero-clock",
      selected_video_integration_id: nil
    }
  end

  # =====================================
  # Updating Meeting Types from Form
  # =====================================

  describe "when updating meeting type from form" do
    test "successfully updates with form parameters" do
      user = insert(:user)
      meeting_type = insert(:meeting_type, user: user)

      form_params = %{
        "name" => "Updated Meeting",
        "duration" => "90",
        "description" => "Updated description",
        "is_active" => "true"
      }

      ui_state = %{
        meeting_mode: "in_person",
        selected_icon: "hero-clock",
        selected_video_integration_id: nil
      }

      assert {:ok, updated} =
               MeetingTypes.update_meeting_type_from_form(meeting_type, form_params, ui_state)

      assert updated.name == "Updated Meeting"
      assert updated.duration_minutes == 90
    end

    test "successfully updates to use CalDAV calendar" do
      user = insert(:user)
      meeting_type = insert(:meeting_type, user: user, calendar_integration_id: nil)

      caldav_path = "/dav/#{user.email}/Calendar/"

      calendar_integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          is_active: true,
          calendar_list: [
            %{
              "id" => caldav_path,
              "name" => "Calendar",
              "selected" => true
            }
          ]
        )

      form_params = %{
        "name" => meeting_type.name,
        "duration" => to_string(meeting_type.duration_minutes),
        "description" => meeting_type.description || "",
        "is_active" => "true",
        "calendar_integration_id" => calendar_integration.id,
        "target_calendar_id" => caldav_path
      }

      ui_state = %{
        meeting_mode: "personal",
        selected_icon: meeting_type.icon || "hero-clock",
        selected_video_integration_id: nil
      }

      assert {:ok, updated} =
               MeetingTypes.update_meeting_type_from_form(meeting_type, form_params, ui_state)

      assert updated.calendar_integration_id == calendar_integration.id
      assert updated.target_calendar_id == caldav_path
    end
  end
end
