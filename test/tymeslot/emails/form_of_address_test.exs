defmodule Tymeslot.Emails.FormOfAddressTest do
  @moduledoc """
  Mail and calendar files to a guest are written in the form of address their
  host chose, German *Sie* or *du*; whatever the host gets stays in the usual
  one.

  The tables render every email a guest can get, and the host's copy of every
  template that has one, for a German host who says *du*
  (`Tymeslot.GuestEmailTestHelpers`). A guest template missing from the table
  fails the test beside it. The other languages are in
  `Tymeslot.Emails.FormOfAddressLanguagesTest`.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :i18n
  @moduletag :integration

  import Mox
  import Tymeslot.AbuseReportTestHelpers
  import Tymeslot.AddressFormTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.GuestEmailTestHelpers

  alias Ecto.Changeset
  alias Swoosh.Email
  alias Tymeslot.AddressForm
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Meetings.CalendarEventBuilder
  alias Tymeslot.Meetings.CalendarExport
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Polls
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SendBookingPaymentRefunded
  alias TymeslotWeb.Gettext.Audience

  alias Tymeslot.Emails.Templates.{
    AppointmentCancellation,
    AppointmentConfirmation,
    BookingApprovalRequest,
    BookingPaymentRefunded,
    BookingRequestOutcome,
    RescheduleRequestLapsed,
    SeriesConfirmation
  }

  # A guest module that renders a part of another template's email.
  @partials [AppointmentConfirmation.PaymentBlocks]

  @formal ~r/\b(Sie|Ihnen|Ihr(e[nmrs]?)?)\b/
  @informal ~r/\b(du|dich|dir|dein(e[nmrs]?)?)\b/i
  @markers ["<<", ">>", "&lt;&lt;", "&gt;&gt;"]

  # Sentences whose *Sie* or *Ihr* means "it", "they" or "her", not the reader.
  @not_the_reader [
    # The request ("Ihre Anfrage"), of a booking still waiting for the host.
    "Sie ist noch nicht bestätigt"
  ]

  @guest_email "ada@example.com"
  @url "https://tymeslot.example.com/link/token"

  setup :verify_on_exit!

  setup do
    TestMocks.setup_all_mocks()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user, _from, _to -> {:ok, []} end)

    with_scoped_config(:tymeslot, :email_service_module, EmailService)
    :ok
  end

  # Everything a reader sees of `email`: no markup, and its calendar files'
  # folded lines joined.
  defp words(%Email{} = email) do
    files =
      for %{content_type: "text/calendar" <> _rest, data: data} <- email.attachments,
          do: String.replace(data, "\r\n ", "")

    Enum.join([email.subject, visible(email.html_body), email.text_body | files], "\n")
  end

  defp visible(html),
    do: String.replace(html, ~r/<style.*?<\/style>|<!--.*?-->|<[^<>|]*>/s, "\n")

  # The sentences of `text` that address the reader as Sie.
  defp formal_words(text) do
    @not_the_reader
    |> Enum.reduce(text, &String.replace(&2, &1, ""))
    |> String.split(~r/[.!?>\n]/)
    |> Enum.filter(&(&1 =~ @formal))
  end

  defp marked?(text), do: String.contains?(text, @markers)

  describe "every email to a guest of a host who says du" do
    setup do
      %{emails: guest_emails(german_host("informal").user)}
    end

    test "says du and never Sie, with no marker left in it", %{emails: emails} do
      assert for(
               {template, name, email} <- emails,
               text = words(email),
               said = formal_words(text),
               said != [] or marked?(text) or not (text =~ @informal),
               do: {template, name, said}
             ) == []
    end

    test "covers every template a guest can get", %{emails: emails} do
      {:ok, modules} = :application.get_key(:tymeslot, :modules)

      guest_templates =
        for module <- modules,
            String.starts_with?(inspect(module), "Tymeslot.Emails.Templates."),
            Audience.audience(module) == :guest,
            module not in @partials,
            do: module

      assert guest_templates != []
      assert guest_templates -- Enum.map(emails, &elem(&1, 0)) == []
    end
  end

  test "a guest of a host who never chose reads Sie" do
    emails = guest_emails(german_host(nil).user)

    # The refund's form is resolved by its worker, not by the template.
    assert for(
             {template, name, email} <- emails,
             template != BookingPaymentRefunded,
             text = words(email),
             formal_words(text) == [] or text =~ @informal or marked?(text),
             do: {template, name}
           ) == []
  end

  test "the abuse report line is in the host's form too" do
    enable_abuse_reports()

    details =
      german_host("informal").user |> german_meeting() |> AppointmentBuilder.from_meeting()

    email = AppointmentConfirmation.render(:attendee, @guest_email, details)

    for body <- [email.html_body, email.text_body],
        do: assert_addressed(body, "Hast du diese E-Mail unerwartet erhalten?", "Haben Sie")
  end

  describe "the host's copy stays formal" do
    setup do
      %{host: german_host("informal").user}
    end

    test "in every template that writes to both", %{host: host} do
      assert for(
               {template, email} <- host_emails(host),
               text = words(email),
               formal_words(text) == [] or text =~ @informal or marked?(text),
               do: template
             ) == []
    end

    test "when it is built while a guest's copy renders", %{host: host} do
      held = german_meeting(host, 4, %{status: :awaiting_approval})
      urls = %{approve_url: @url, decline_url: @url}
      render = fn -> BookingApprovalRequest.render(:request, held, urls, "de") end

      usual = render.()
      assert formal_words(words(usual)) != []

      AddressForm.with_form(:informal, fn ->
        assert words(render.()) == words(usual)

        assert Enum.reject(host_emails(host), fn {_template, email} ->
                 formal_words(words(email)) != [] and not (words(email) =~ @informal)
               end) == []
      end)
    end
  end

  describe "calendar entries" do
    setup do
      user = german_host("informal").user
      %{user: user, meeting: german_meeting(user)}
    end

    # The entry's own lines address nobody today; this holds any that comes to.
    test "a guest's calendar file addresses nobody formally", %{user: user, meeting: meeting} do
      guest = invite_guest(meeting)

      assert {:ok, file} = CalendarExport.meeting(meeting.uid, user.id)
      assert {:ok, google} = CalendarExport.meeting(meeting.uid, user.id, :google)
      assert {:ok, guest_file} = CalendarExport.guest(guest.rsvp_token)

      assert file =~ "Videoanruf"

      for entry <- [file, guest_file, URI.decode(google)] do
        assert formal_words(entry) == []
        refute marked?(entry)
      end
    end

    test "the host's calendar event does not depend on the guests' form", %{meeting: meeting} do
      usual = CalendarEventBuilder.build_event_data(meeting)
      assert usual.description =~ "Teilnehmer"

      AddressForm.with_form(:informal, fn ->
        assert CalendarEventBuilder.build_event_data(meeting) == usual
      end)
    end
  end

  test "a batch to two guests in German and English" do
    # Guests with a language of their own, as a poll's confirmation makes them.
    meeting = german_meeting(german_host("informal").user)
    {:ok, guests} = Guests.create_for_meeting(meeting.id, ["de@example.com", "en@example.com"])

    guests =
      for guest <- guests do
        locale = guest.email |> String.split("@") |> hd()
        guest |> Changeset.change(locale: locale) |> Repo.update!()
      end

    assert length(guests) == 2

    deliver("send_confirmation_emails", %{"meeting_id" => meeting.id})

    emails = sent_emails()
    german = words(to(emails, "de@example.com"))
    english = words(to(emails, "en@example.com"))

    assert german =~ @informal
    assert formal_words(german) == []
    assert english =~ "Will you be there?"
    refute english =~ @informal
    refute marked?(english)
  end

  test "a cancelled poll is announced in the host's form" do
    user = german_host("informal").user
    {poll, _invitee, _slot} = german_poll(user)

    assert {:ok, _cancelled} = Polls.cancel_poll(poll.id, user.id)
    Oban.drain_queue(queue: :emails, with_recursion: true)

    announcement = sent_emails() |> to(@guest_email) |> words()
    assert announcement =~ @informal
    assert formal_words(announcement) == []
    refute marked?(announcement)
  end

  test "the host's form is read once however many recipients a payload has" do
    user = german_host("informal").user
    details = user |> german_meeting() |> AppointmentBuilder.from_meeting()
    series = german_series(user)
    ref = TelemetryCapture.attach([[:tymeslot, :repo, :query]])

    for _guest <- 1..3, do: AppointmentConfirmation.render(:guest, @guest_email, details)
    SeriesConfirmation.render(:attendee, @guest_email, series)

    refute_received {[:tymeslot, :repo, :query], ^ref, _measurements, %{source: "profiles"}}
  end

  describe "a guest of a deleted host" do
    setup do
      with_scoped_config(:tymeslot, :booking_address_form, "informal")
      user = german_host("formal").user
      user_id = user.id
      Repo.delete!(user)
      %{user_id: user_id}
    end

    test "gets the instance's form in what is rendered from their meeting" do
      meeting = german_meeting(nil)
      confirmation = AppointmentBuilder.from_meeting(meeting)

      for email <- [
            AppointmentCancellation.render(:attendee, @guest_email, confirmation),
            BookingRequestOutcome.render(:expired, meeting),
            RescheduleRequestLapsed.render(meeting)
          ] do
        assert words(email) =~ @informal
        assert formal_words(words(email)) == []
      end
    end

    test "gets the instance's form, and the mail still goes out", %{user_id: user_id} do
      meeting = german_meeting(nil)

      payment =
        insert(:booking_payment,
          meeting_id: meeting.id,
          host_user_id: user_id,
          host_deleted_at: DateTime.utc_now(:second),
          attendee_email: @guest_email,
          status: :refunded,
          refunded_amount_cents: 5000
        )

      assert :ok = perform_job(SendBookingPaymentRefunded, %{"booking_payment_id" => payment.id})

      assert [email] = sent_emails()
      assert_addressed(email.text_body, "deine Zahlung", "Ihre Zahlung")
    end
  end

  test "a refund notice is in the host's form" do
    user = german_host("informal").user
    meeting = german_meeting(user)

    payment =
      insert(:booking_payment,
        meeting_id: meeting.id,
        host_user_id: user.id,
        attendee_email: @guest_email,
        status: :refunded,
        refunded_amount_cents: 5000
      )

    assert :ok = perform_job(SendBookingPaymentRefunded, %{"booking_payment_id" => payment.id})

    assert [email] = sent_emails()
    assert_addressed(email.text_body, "deine Zahlung", "Ihre Zahlung")
  end

  test "a booking is confirmed, reminded of and cancelled in the host's form" do
    host = german_host("informal")
    type = insert(:meeting_type, user: host.user, duration_minutes: 30)

    assert {:ok, meeting} =
             Create.execute(
               %{
                 date: Date.add(Date.utc_today(), 3),
                 time: "14:00",
                 duration: "30min",
                 user_timezone: "Etc/UTC",
                 organizer_user_id: host.user.id,
                 meeting_type_id: type.id,
                 attendee_locale: "de"
               },
               %{"name" => "Ada Lovelace", "email" => @guest_email, "message" => ""}
             )

    Oban.drain_queue(queue: :emails, with_recursion: true)
    confirmations = sent_emails()

    deliver("send_reminder_emails", %{
      "meeting_id" => meeting.id,
      "reminder_value" => 3,
      "reminder_unit" => "days",
      "relevant_until" => DateTime.to_iso8601(meeting.start_time)
    })

    reminders = sent_emails()

    assert {:ok, _cancelled} = Cancel.execute(meeting)
    Oban.drain_queue(queue: :emails, with_recursion: true)
    cancellations = sent_emails()

    for emails <- [confirmations, reminders, cancellations] do
      booker = words(to(emails, @guest_email))
      organiser = words(to(emails, meeting.organizer_email))

      assert booker =~ @informal
      assert formal_words(booker) == []
      refute marked?(booker)

      assert formal_words(organiser) != []
      refute organiser =~ @informal
    end
  end

  defp deliver(action, args),
    do: assert(:ok = perform_job(EmailWorker, Map.put(args, "action", action)))

  defp sent_emails(acc \\ []) do
    receive do
      {:email, email} -> sent_emails([email | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp to(emails, address) do
    assert [email] = Enum.filter(emails, fn %{to: [{_name, to}]} -> to == address end)
    email
  end
end
