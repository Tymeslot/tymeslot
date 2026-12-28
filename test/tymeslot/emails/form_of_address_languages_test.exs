defmodule Tymeslot.Emails.FormOfAddressLanguagesTest do
  @moduledoc """
  Every language with a second form of address reads its own in a guest's
  email. `Tymeslot.Emails.FormOfAddressTest` holds each template to the host's
  form in German, and the catalogue checks each language's wording; what is
  left to show here is that the form a language has is the one its guests get.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :i18n
  @moduletag :integration

  import Tymeslot.AvailabilityTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.AddressForm
  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.Emails.Templates.AppointmentConfirmation
  alias Tymeslot.TestMocks

  setup do
    TestMocks.setup_all_mocks()

    host =
      create_always_bookable_profile(timezone: "Etc/UTC", profile: %{full_name: "Grace Hopper"})

    start_time = DateTime.add(DateTime.utc_now(:second), 3, :day)

    meeting =
      insert(:meeting,
        organizer_user_id: host.user.id,
        organizer_name: "Grace Hopper",
        attendee_name: "Ada Lovelace",
        attendee_message: nil,
        start_time: start_time,
        end_time: DateTime.add(start_time, 1, :hour)
      )

    %{profile: Repo.preload(host.user, :profile, force: true).profile, meeting: meeting}
  end

  test "each one's confirmation is in the second form only when the host chose it", context do
    forms = AddressForm.alternatives()
    assert map_size(forms) > 1

    for {locale, form} <- forms do
      usual = confirmation(context, locale, "usual")
      informal = confirmation(context, locale, "informal")
      formal = confirmation(context, locale, "formal")

      {second, unavailable} =
        if form == :informal, do: {informal, formal}, else: {formal, informal}

      assert second != usual, "#{locale} reads the same in its #{form} form"
      assert unavailable == usual, "#{locale} has no such form, so it keeps its usual one"

      for marker <- ["<<", ">>", "&lt;&lt;", "&gt;&gt;"], do: refute(usual <> second =~ marker)
    end
  end

  # The subject and both bodies. The calendar file is left out: it carries the
  # second it was made in.
  defp confirmation(%{profile: profile, meeting: meeting}, locale, choice) do
    profile |> Changeset.change(guest_address_form: choice) |> Repo.update!()
    meeting = meeting |> Changeset.change(attendee_locale: locale) |> Repo.update!()

    details = AppointmentBuilder.from_meeting(meeting)
    email = AppointmentConfirmation.render(:attendee, meeting.attendee_email, details)

    Enum.join([email.subject, email.html_body, email.text_body], "\n")
  end
end
