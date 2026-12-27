defmodule Tymeslot.Notifications.Email.EndChangeDeliveryOutcomeTest do
  @moduledoc """
  Verifies end-change snoozes preserve successful claims and the host's
  reached count, and that the host is told without waiting for a guest.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :emails
  @moduletag :workers
  @moduletag sync: :app_env

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingCalendarQueries
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    with_config(:tymeslot, custom_sender_enabled: false, email_service_module: EmailServiceMock)
    :ok
  end

  for reason <- [:rate_limited, :circuit_open], role <- [:attendee, :host] do
    test "#{role} #{reason} snoozes and resumes without repeating reached recipients" do
      meeting = insert(:meeting)
      original_end = DateTime.add(meeting.end_time, -30, :minute)
      meeting = meeting |> Changeset.change(notified_end_time: original_end) |> Repo.update!()
      {:ok, [guest]} = Guests.create_for_meeting(meeting.id, ["guest@example.com"])
      guest |> Changeset.change(notified_end_time: original_end) |> Repo.update!()

      if unquote(role) == :attendee do
        expect(EmailServiceMock, :send_end_change_to_attendee, fn _email, _details ->
          {:error, unquote(reason)}
        end)
      end

      expect(EmailServiceMock, :send_end_change_to_attendee, fn _email, _details ->
        {:ok, :sent}
      end)

      expect(EmailServiceMock, :send_guest_end_change, fn _email, _details -> {:ok, :sent} end)

      if unquote(role) == :host do
        expect(EmailServiceMock, :send_end_change_to_organizer, fn _meeting, _email, notice ->
          assert notice.attendees == [meeting.attendee_name]
          assert notice.guests == 1
          {:error, unquote(reason)}
        end)
      end

      expect(EmailServiceMock, :send_end_change_to_organizer, fn _meeting, _email, notice ->
        assert notice.attendees == [meeting.attendee_name]
        assert notice.guests == 1
        assert notice.previous_end_time == original_end
        {:ok, :sent}
      end)

      job =
        %{
          "action" => "send_end_change_emails",
          "meeting_id" => meeting.id,
          "start_time" => DateTime.to_iso8601(meeting.start_time)
        }
        |> EmailWorker.new()
        |> Oban.insert!()

      assert {:snooze, seconds} = EmailWorker.perform(%{job | attempt: 1})
      assert seconds > 0
      assert :ok = EmailWorker.perform(%{job | attempt: 2})
      assert Repo.reload!(meeting).notified_end_time == meeting.end_time
      assert Repo.reload!(guest).notified_end_time == meeting.end_time
    end
  end

  for reason <- [:rate_limited, :circuit_open] do
    test "a guest's #{reason} does not hold back the host, and its retry writes to that guest alone" do
      meeting = insert(:meeting)
      original_end = DateTime.add(meeting.end_time, -30, :minute)
      meeting = meeting |> Changeset.change(notified_end_time: original_end) |> Repo.update!()

      {:ok, guests} =
        Guests.create_for_meeting(meeting.id, ["held@example.com", "told@example.com"])

      for guest <- guests,
          do: guest |> Changeset.change(notified_end_time: original_end) |> Repo.update!()

      record_sends(%{"held@example.com" => unquote(reason)})
      job = insert_job(meeting)

      assert {:snooze, seconds} = EmailWorker.perform(%{job | attempt: 1})
      assert seconds > 0

      assert Enum.sort(sends()) ==
               Enum.sort([
                 {:attendee, meeting.attendee_email},
                 {:guest, "held@example.com"},
                 {:guest, "told@example.com"},
                 {:host, original_end, [meeting.attendee_name], 1}
               ])

      record_sends(%{})
      assert :ok = EmailWorker.perform(%{job | attempt: 2})
      assert sends() == [{:guest, "held@example.com"}]

      assert Enum.map(guests, &Repo.reload!(&1).notified_end_time) ==
               [meeting.end_time, meeting.end_time]
    end
  end

  # The meeting's own record is what the next notice to the host says the end
  # was, and the host has heard of only the first change.
  test "a guest's retry leaves a group meeting's record at the end the host was told" do
    meeting = insert(:group_meeting)
    original_end = DateTime.add(meeting.end_time, -30, :minute)
    meeting = meeting |> Changeset.change(notified_end_time: original_end) |> Repo.update!()
    insert(:participant, meeting: meeting, notified_end_time: original_end)
    {:ok, [guest]} = Guests.create_for_meeting(meeting.id, ["held@example.com"])
    guest |> Changeset.change(notified_end_time: original_end) |> Repo.update!()

    record_sends(%{"held@example.com" => :rate_limited})
    job = insert_job(meeting)

    assert {:snooze, _seconds} = EmailWorker.perform(%{job | attempt: 1})
    assert Enum.count(sends(), &match?({:host, ^original_end, _names, 0}, &1)) == 1
    assert Repo.reload!(meeting).notified_end_time == meeting.end_time

    later_end = DateTime.add(meeting.end_time, 30, :minute)
    assert {:ok, _changed} = MeetingCalendarQueries.update_end_time(meeting, later_end)

    record_sends(%{})
    assert :ok = EmailWorker.perform(%{job | attempt: 2})
    assert sends() == [{:guest, "held@example.com"}]
    assert Repo.reload!(meeting).notified_end_time == meeting.end_time
  end

  test "a guest whose copy keeps failing is tried again minutes later, not within seconds" do
    meeting = insert(:meeting)
    {:ok, [guest]} = Guests.create_for_meeting(meeting.id, ["guest@example.com"])
    original_end = DateTime.add(meeting.end_time, -30, :minute)
    guest |> Changeset.change(notified_end_time: original_end) |> Repo.update!()

    expect(EmailServiceMock, :send_guest_end_change, fn _email, _details ->
      {:error, {500, %{"message" => "failed to queue messages"}}}
    end)

    job =
      %{
        "action" => "send_end_change_emails",
        "meeting_id" => meeting.id,
        "start_time" => DateTime.to_iso8601(meeting.start_time)
      }
      |> EmailWorker.new()
      |> Oban.insert!()

    assert {:snooze, seconds} = EmailWorker.perform(%{job | attempt: 1})
    assert seconds > 60
  end

  defp insert_job(meeting) do
    %{
      "action" => "send_end_change_emails",
      "meeting_id" => meeting.id,
      "start_time" => DateTime.to_iso8601(meeting.start_time)
    }
    |> EmailWorker.new()
    |> Oban.insert!()
  end

  # Reports every attempted send to the test; `refusals` gives the reason each
  # address in it is refused with.
  defp record_sends(refusals) do
    test_pid = self()

    answer = fn email ->
      case refusals do
        %{^email => reason} -> {:error, reason}
        _accepted -> {:ok, :sent}
      end
    end

    stub(EmailServiceMock, :send_end_change_to_attendee, fn email, _details ->
      send(test_pid, {:tried, {:attendee, email}})
      answer.(email)
    end)

    stub(EmailServiceMock, :send_guest_end_change, fn email, _details ->
      send(test_pid, {:tried, {:guest, email}})
      answer.(email)
    end)

    stub(EmailServiceMock, :send_end_change_to_organizer, fn _meeting, email, notice ->
      told = {:host, notice.previous_end_time, notice.attendees, notice.guests}
      send(test_pid, {:tried, told})
      answer.(email)
    end)
  end

  defp sends do
    receive do
      {:tried, send} -> [send | sends()]
    after
      0 -> []
    end
  end
end
