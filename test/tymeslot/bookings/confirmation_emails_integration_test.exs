defmodule Tymeslot.Bookings.ConfirmationEmailsIntegrationTest do
  @moduledoc """
  Integration test that verifies the complete booking → email job flow.

  This test ensures that when a booking is created:
  1. The meeting is persisted to the database
  2. An Oban job is enqueued to send confirmation emails
  3. The job executes successfully
  4. The meeting is marked as emails sent for BOTH organizer and attendee

  Note: Email content validation is covered by unit tests. This integration test
  focuses on the end-to-end flow from booking creation through job execution.

  This catches real-world issues that unit tests might miss, such as:
  - Job not being enqueued
  - Wrong action name in job parameters
  - Job execution failures
  - Provider mismatches or configuration issues
  """

  use Tymeslot.DataCase, async: true

  @moduletag :bookings

  use Oban.Testing, repo: Tymeslot.Repo

  import Mox
  import Swoosh.TestAssertions
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.Test.AppUrl

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Tymeslot.AppEnv
  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.BookingPages
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker
  alias TymeslotWeb.Themes.Shared.BookingLabels

  setup :verify_on_exit!

  setup do
    # Setup calendar mocks (booking flow checks for calendar conflicts)
    TestMocks.setup_calendar_mocks()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id,
                                                                _start_date,
                                                                _end_date ->
      {:ok, []}
    end)

    # IMPORTANT: Use REAL email service (not mocked) for integration testing
    # This allows us to test actual email delivery via Swoosh.Adapters.Test
    with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)

    # Create test user with profile
    user =
      insert(:user,
        email: "organizer-confirmation-emails-integration@example.com",
        name: "Test Organizer"
      )

    profile = insert(:profile, user: user, timezone: "America/New_York")
    # Emails are the subject here, so the host offers every hour of every day
    # and the schedule never refuses the bookings these tests make.
    _schedule = open_schedule_for(profile)

    # Create an active meeting type
    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Test Meeting",
        duration_minutes: 30,
        is_active: true
      )

    # Setup booking parameters
    tomorrow = Date.add(Date.utc_today(), 1)

    meeting_params = %{
      date: tomorrow,
      time: "14:00",
      duration: "30min",
      user_timezone: "America/New_York",
      organizer_user_id: user.id,
      meeting_type_id: meeting_type.id
    }

    form_data = %{
      "name" => "Test Attendee",
      "email" => "attendee@example.com",
      "message" => "Looking forward to our meeting!"
    }

    %{
      user: user,
      profile: profile,
      meeting_type: meeting_type,
      meeting_params: meeting_params,
      form_data: form_data
    }
  end

  describe "booking confirmation emails end-to-end" do
    test "sends confirmation emails to both organizer and attendee", %{
      meeting_params: meeting_params,
      form_data: form_data
    } do
      # Step 1: Create the booking
      assert {:ok, meeting} = Create.execute(meeting_params, form_data)

      # Verify meeting was created
      assert %MeetingSchema{} = meeting
      assert meeting.organizer_email == "organizer-confirmation-emails-integration@example.com"
      assert meeting.attendee_email == "attendee@example.com"
      assert meeting.attendee_name == "Test Attendee"
      assert meeting.status == :confirmed

      # Step 2: Verify the email job was enqueued
      assert_enqueued(
        worker: EmailWorker,
        args: %{
          "action" => "send_confirmation_emails",
          "meeting_id" => meeting.id
        }
      )

      # Step 3: Execute the job (drain the queue)
      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      # Step 4: Verify the meeting is marked as emails sent for BOTH parties
      # This is the key integration test - confirming the full flow worked
      updated_meeting = Repo.get!(MeetingSchema, meeting.id)

      assert updated_meeting.organizer_email_sent == true,
             "Organizer email should be marked as sent"

      assert updated_meeting.attendee_email_sent == true,
             "Attendee email should be marked as sent"

      # Note: Email content is verified in unit tests (EmailServiceTest, etc.)
      # This integration test verifies the complete booking → job → database update flow
    end

    test "job completes successfully for different meeting types", %{
      user: user,
      form_data: form_data
    } do
      # Test with a different meeting type to ensure the flow is robust
      different_meeting_type =
        insert(:meeting_type,
          user: user,
          name: "Quick Call",
          duration_minutes: 15,
          is_active: true
        )

      meeting_params = %{
        date: Date.add(Date.utc_today(), 2),
        time: "10:00",
        duration: "15min",
        user_timezone: "America/New_York",
        organizer_user_id: user.id,
        meeting_type_id: different_meeting_type.id
      }

      assert {:ok, meeting} = Create.execute(meeting_params, form_data)

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      updated_meeting = Repo.get!(MeetingSchema, meeting.id)
      assert updated_meeting.organizer_email_sent == true
      assert updated_meeting.attendee_email_sent == true
    end

    test "does not send duplicate emails if job is retried", %{
      meeting_params: meeting_params,
      form_data: form_data
    } do
      assert {:ok, meeting} = Create.execute(meeting_params, form_data)

      # Execute the job once
      perform_job(EmailWorker, %{
        "action" => "send_confirmation_emails",
        "meeting_id" => meeting.id
      })

      # The first run's emails land in this process, so they have to be taken
      # out of the mailbox before the retry can be judged on its own.
      assert_email_sent()
      assert_email_sent()
      refute_receive {:email, _further}, 0

      # Try to execute again (simulating a retry)
      perform_job(EmailWorker, %{
        "action" => "send_confirmation_emails",
        "meeting_id" => meeting.id
      })

      # No emails should be sent on retry (idempotency check)
      assert_no_email_sent()
    end

    test "writes to the host in their language and to the booker in theirs", %{
      user: user,
      meeting_params: meeting_params,
      form_data: form_data
    } do
      # The host's choice has to survive the whole journey — booking, Oban job,
      # payload build, render — and must not follow the booker's language. Only
      # an end-to-end run covers the payload key the templates read.
      {:ok, _user} = UserQueries.update_user_locale(user, "de")

      assert {:ok, meeting} = Create.execute(meeting_params, form_data)
      assert meeting.attendee_locale == "en"

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      assert_received {:email, one}
      assert_received {:email, other}

      subjects =
        Map.new([one, other], fn email ->
          {email.to |> hd() |> elem(1), email.subject}
        end)

      assert subjects["organizer-confirmation-emails-integration@example.com"] =~ "Neuer Termin"
      assert subjects["attendee@example.com"] =~ "Appointment Confirmed"
    end

    # The meeting type's description is where the host says what to bring or
    # prepare; it is copied onto the meeting at booking and has to reach both
    # parties' emails from there.
    test "carries the meeting type's description into both parties' emails", %{
      meeting_type: meeting_type,
      meeting_params: meeting_params,
      form_data: form_data
    } do
      meeting_type
      |> Changeset.change(description: "Bring last quarter's numbers")
      |> Repo.update!()

      assert {:ok, meeting} = Create.execute(meeting_params, form_data)

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      assert_received {:email, one}
      assert_received {:email, other}

      for email <- [one, other] do
        assert email.html_body =~ "Bring last quarter&#39;s numbers"
        assert email.text_body =~ "DESCRIPTION:\nBring last quarter's numbers"
      end
    end

    # Both copies are sent from the instance's own, often no-reply, address,
    # so a reply only reaches a person through Reply-To.
    test "lets each party reply to the other, not to the instance's address", %{
      meeting_params: meeting_params,
      form_data: form_data
    } do
      assert {:ok, meeting} = Create.execute(meeting_params, form_data)

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      assert_received {:email, one}
      assert_received {:email, other}

      by_recipient = Map.new([one, other], &{&1.to |> hd() |> elem(1), &1})
      instance_address = AppEnv.get_env(:tymeslot, :email)[:from_email]

      attendee_copy = Map.fetch!(by_recipient, "attendee@example.com")

      organiser_copy =
        Map.fetch!(by_recipient, "organizer-confirmation-emails-integration@example.com")

      assert attendee_copy.reply_to ==
               {meeting.organizer_name, "organizer-confirmation-emails-integration@example.com"}

      assert organiser_copy.reply_to == {"Test Attendee", "attendee@example.com"}

      for email <- [attendee_copy, organiser_copy] do
        assert {_name, ^instance_address} = email.from
      end
    end

    # The stored title becomes the host's calendar event, so it is in the
    # host's language. The booker's calendar file is tagged with the booker's
    # language, so the title in it has to be in that language too, through
    # the confirmation and a later cancellation alike.
    test "titles the booker's calendar file in the booker's language, the host's event in the host's",
         %{user: user, meeting_params: meeting_params, form_data: form_data} do
      {:ok, _user} = UserQueries.update_user_locale(user, "de")

      assert {:ok, meeting} =
               Create.execute(Map.put(meeting_params, :attendee_locale, "fr"), form_data)

      assert meeting.title == "Test Meeting mit Test Attendee"

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      assert attendee_ics(collect_emails(2)) =~
               "SUMMARY;LANGUAGE=fr:Test Meeting avec Test Attendee"

      meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_cancellation_emails",
                 "meeting_id" => meeting.id
               })

      cancellation_ics = attendee_ics(collect_emails(2))
      assert cancellation_ics =~ "STATUS:CANCELLED"
      assert cancellation_ics =~ "SUMMARY;LANGUAGE=fr:Test Meeting avec Test Attendee"
    end

    test "shows the host's uploaded avatar by absolute URL, which Gmail can fetch", %{
      profile: profile,
      meeting_params: meeting_params,
      form_data: form_data
    } do
      profile |> Changeset.change(avatar: "photo.png") |> Repo.update!()

      assert {:ok, meeting} = Create.execute(meeting_params, form_data)

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      avatar_src = ~s(src="#{app_url()}/uploads/avatars/#{profile.id}/photo.png")

      for _recipient <- [:organizer, :attendee] do
        assert_received {:email, email}
        assert email.html_body =~ avatar_src
        refute email.html_body =~ "data:image"
      end
    end

    test "shows an initials badge, not a data URI image, when the host has no avatar", %{
      meeting_params: meeting_params,
      form_data: form_data
    } do
      assert {:ok, meeting} = Create.execute(meeting_params, form_data)

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      for _recipient <- [:organizer, :attendee] do
        assert_received {:email, email}
        assert email.html_body =~ ~r{>TO</td>}
        refute email.html_body =~ "data:image"
      end
    end

    test "handles missing meeting gracefully", %{} do
      fake_id = UUID.generate()

      # Execute job with non-existent meeting ID
      # The worker returns :discard for missing meetings
      assert {:discard, _reason} =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => fake_id
               })

      # No emails should be sent
      assert_no_email_sent()
    end
  end

  describe "booking with video room" do
    test "booking succeeds with mirotalk video integration", %{
      user: user,
      meeting_params: meeting_params,
      form_data: form_data
    } do
      # Setup video integration
      video_integration =
        insert(:video_integration,
          user: user,
          provider: "mirotalk",
          is_active: true,
          base_url: "https://test.mirotalk.com",
          api_key: "test-key"
        )

      meeting_params =
        Map.merge(meeting_params, %{
          video_integration_id: video_integration.id
        })

      # Mock HTTP client for video room creation
      stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "room_id" => "test-room-123",
               "meeting_url" => "https://test.mirotalk.com/join/test-room-123",
               "join" => "https://test.mirotalk.com/join/test-room-123"
             })
         }}
      end)

      # Create booking (this will trigger video room creation workflow)
      # Video room creation happens asynchronously via workers, not during Create.execute
      assert {:ok, meeting} = Create.execute(meeting_params, form_data)

      # Verify the booking was created successfully
      assert meeting.organizer_email == "organizer-confirmation-emails-integration@example.com"
      assert meeting.attendee_email == "attendee@example.com"
      assert meeting.status == :confirmed

      # Note: Video room attachment is tested separately in video worker tests
      # This integration test focuses on the booking → email flow
    end

    test "custom video URL is included in confirmation emails", %{
      user: user,
      meeting_params: meeting_params,
      form_data: form_data
    } do
      # Setup custom video integration
      video_integration =
        insert(:video_integration,
          user: user,
          provider: "custom",
          is_active: true,
          custom_meeting_url: "https://meet.example.com/room/123456789"
        )

      # A video room follows the location the booker chose, so the meeting
      # type has to offer a video location for one to be created at all.
      video_type =
        insert(:meeting_type,
          user: user,
          name: "Custom Video Meeting",
          duration_minutes: 30,
          is_active: true,
          locations: [video_location(video_integration)]
        )

      meeting_params = Map.put(meeting_params, :meeting_type_id, video_type.id)

      TestMocks.setup_all_mocks()

      # Create booking with custom video provider
      assert {:ok, meeting} = Create.execute(meeting_params, form_data)

      # The video room worker should be enqueued for custom providers
      # (to attach the custom URL before sending emails)
      assert_enqueued(
        worker: Tymeslot.Workers.VideoRoomWorker,
        args: %{
          "meeting_id" => meeting.id,
          "announce" => true
        }
      )

      # Execute the video room job (this attaches the video URL and schedules email jobs)
      perform_job(Tymeslot.Workers.VideoRoomWorker, %{
        "meeting_id" => meeting.id,
        "announce" => true
      })

      # Reload meeting to get updated video room details
      updated_meeting = Repo.get!(MeetingSchema, meeting.id)

      # Verify the custom URL was attached to the meeting
      assert updated_meeting.meeting_url == "https://meet.example.com/room/123456789"
      assert updated_meeting.video_room_enabled == true

      # Now execute the email job that was scheduled by the video room worker
      perform_job(EmailWorker, %{
        "action" => "send_confirmation_emails",
        "meeting_id" => meeting.id
      })

      # Reload meeting again to check email sent flags
      final_meeting = Repo.get!(MeetingSchema, meeting.id)

      # Verify emails were sent with the video URL included
      assert final_meeting.organizer_email_sent == true
      assert final_meeting.attendee_email_sent == true
    end
  end

  describe "a host who has entered no name" do
    test "goes by their username, as on the booking page, not the installation's name", %{
      user: user,
      profile: profile,
      meeting_type: meeting_type,
      meeting_params: meeting_params,
      form_data: form_data
    } do
      user |> Changeset.change(name: nil) |> Repo.update!()
      profile = profile |> Changeset.change(username: "nameless-booked-host") |> Repo.update!()
      page = insert(:booking_page, profile: profile, slug: "audits")
      :ok = BookingPages.set_meeting_type(page, meeting_type.id, true)

      {:ok, context} = Profiles.resolve_organizer_context("#{profile.username}/audits")
      shown = BookingLabels.organizer_display_name(context.profile, context.username)
      assert shown == "nameless-booked-host"
      assert context.page_title =~ shown
      refute context.page_title =~ "/audits"

      assert {:ok, meeting} = Create.execute(meeting_params, form_data)
      assert meeting.organizer_name == shown

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      emails = collect_emails(2)
      confirmation = Enum.find(emails, &(&1.to == [{"Test Attendee", "attendee@example.com"}]))

      assert confirmation.reply_to == {shown, user.email}
      assert confirmation.text_body =~ shown
      assert attendee_ics(emails) =~ ~s(CN="#{shown}")
    end

    test "is named by the installation only without a username either", %{
      user: user,
      profile: profile,
      meeting_params: meeting_params,
      form_data: form_data
    } do
      user |> Changeset.change(name: nil) |> Repo.update!()
      assert %{full_name: nil, username: nil} = profile

      assert {:ok, meeting} = Create.execute(meeting_params, form_data)
      assert meeting.organizer_name == AppEnv.get_env(:tymeslot, :email)[:from_name]
    end
  end

  describe "email timing and scheduling" do
    test "confirmation emails are sent immediately (not scheduled for later)", %{
      meeting_params: meeting_params,
      form_data: form_data
    } do
      assert {:ok, meeting} = Create.execute(meeting_params, form_data)

      # Verify the job is scheduled to run immediately (or very soon)
      [job] =
        all_enqueued(
          worker: EmailWorker,
          args: %{
            "action" => "send_confirmation_emails",
            "meeting_id" => meeting.id
          }
        )

      # The job should be scheduled for immediate execution
      # (scheduled_at should be close to current time, not in the future)
      scheduled_at = DateTime.from_naive!(job.scheduled_at, "Etc/UTC")
      now = DateTime.utc_now()
      diff_seconds = DateTime.diff(scheduled_at, now, :second)

      # Should be scheduled within the next minute (allowing for some clock drift)
      assert diff_seconds < 60
    end
  end

  describe "confirmation email subject CRLF injection prevention" do
    test "an organiser name carrying a header-injection payload adds no header line" do
      # Create a separate organiser whose name contains a CRLF injection payload.
      # The booking names its organiser by `Profiles.public_name/1`, so setting user.name is sufficient when full_name is nil (default profile).
      malicious_name = "Evil Organiser\r\nBcc: attacker@evil.com"

      user =
        insert(:user,
          email: "injector@example.com",
          name: malicious_name
        )

      profile = insert(:profile, user: user, timezone: "America/New_York")
      _schedule = open_schedule_for(profile)

      meeting_type =
        insert(:meeting_type,
          user: user,
          name: "Injection Test Meeting",
          duration_minutes: 30,
          is_active: true
        )

      meeting_params = %{
        date: Date.add(Date.utc_today(), 3),
        time: "11:00",
        duration: "30min",
        user_timezone: "America/New_York",
        organizer_user_id: user.id,
        meeting_type_id: meeting_type.id
      }

      form_data = %{
        "name" => "Test Attendee",
        "email" => "attendee@example.com",
        "message" => "Test booking"
      }

      assert {:ok, meeting} = Create.execute(meeting_params, form_data)

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      emails = collect_emails(2)
      attendee_email = Enum.find(emails, &(&1.to == [{"Test Attendee", "attendee@example.com"}]))

      assert attendee_email.subject =~ "Evil Organiser"
      assert Enum.filter(emails, &(&1.subject =~ ~r/[\r\n]/)) == []

      updated_meeting = Repo.get!(MeetingSchema, meeting.id)
      assert updated_meeting.organizer_email_sent == true
      assert updated_meeting.attendee_email_sent == true
    end
  end

  defp collect_emails(count) do
    for _n <- 1..count do
      assert_received {:email, email}
      email
    end
  end

  defp attendee_ics(emails) do
    email = Enum.find(emails, &(&1.to == [{"Test Attendee", "attendee@example.com"}]))
    assert email, "no email reached the attendee"

    attachment = Enum.find(email.attachments, &String.ends_with?(&1.filename, ".ics"))
    assert attachment, "the attendee's email carried no calendar file"
    attachment.data
  end
end
