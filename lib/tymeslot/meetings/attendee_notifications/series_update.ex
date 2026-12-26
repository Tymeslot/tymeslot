defmodule Tymeslot.Meetings.AttendeeNotifications.SeriesUpdate do
  @moduledoc """
  The update emails of an edit of this and every following occurrence of a
  recurring series, or of all of them, sent at once.

  The guests of the edited occurrence share one email job, which describes
  that occurrence and changes the further entries each of them holds. A guest
  who is on other dates of the series but not on that one
  (`SeriesGuests`) must not be sent its entry, which would invite them back to
  it. Their email describes a date they hold instead, the next one due, and
  changes the others they hold with it.
  """

  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.Charges
  alias Tymeslot.Meetings.AttendeeNotifications.EventSnapshot
  alias Tymeslot.Meetings.AttendeeNotifications.IcalMethod
  alias Tymeslot.Meetings.AttendeeNotifications.Recipients
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesGuests
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity

  # An event no write to its series answered (`:guest_entry`).
  defguardp unanswered(event)
            when not is_map_key(event, :guest_entry) or is_nil(event.guest_entry)

  @doc """
  Sends the update of the edit that left the occurrence `original` as
  `updated`; see
  `Tymeslot.Meetings.AttendeeNotifications.series_updated_confirm/4`.
  """
  @spec send(map(), map(), pos_integer(), :following | :all) ::
          {:ok, :sent | :noop} | {:error, term()}
  def send(original, updated, owner_user_id, scope) do
    ical_uid = SeriesIdentity.entry_uid(updated)
    held = AttendeeNotifications.sent_sequence(original, ical_uid)
    {method, sequence} = IcalMethod.for(:event_updated, current_sequence: held)

    others = other_entries(scope, original, updated, sequence)
    excluded = Recipients.excluded(updated, owner_user_id)
    guests = guests(updated, excluded)
    absent = Enum.reject(absent_guests(original, updated), &(&1 in excluded or &1 in guests))

    own = SeriesIdentity.sent_entry(updated, ical_uid, sequence)

    emails =
      own_email(guests, original, updated, own, others) ++
        Enum.map(by_held_entries(absent, others), &absent_email(&1, original, updated))

    context = %{user_id: owner_user_id, method: method, series: scope}

    with [_one | _more] <- emails,
         :ok <- Charges.before_send(Enum.flat_map(emails, & &1.to), updated, owner_user_id),
         :ok <- schedule_each(emails, context) do
      record(scope, updated, {own, guests}, others)
      {:ok, :sent}
    else
      [] -> {:ok, :noop}
      {:error, reason} -> {:error, reason}
    end
  end

  defp guests(event, excluded) do
    event
    |> Map.get(:attendees)
    |> List.wrap()
    |> Enum.map(&Recipients.email/1)
    |> Enum.reject(&(is_nil(&1) or &1 in excluded))
    |> Enum.uniq()
  end

  # The write answers who they are, having dropped the rows that tell
  # (`MovedEntries.rewritten/4`). Without its answer, the rows still do.
  defp absent_guests(original, updated) when unanswered(updated),
    do: SeriesGuests.on_other_dates(original)

  defp absent_guests(_original, %{guest_entry: entry}), do: Map.get(entry, :other_guests, [])

  # An email about every occurrence changes every entry of the series the
  # guest holds besides the edited occurrence's own: the one the series'
  # invitation made, and each recorded for an occurrence emailed about on
  # its own (`SeriesIdentity.moved_entries/2`), for the guests who hold it.
  # One about this occurrence and the following ones changes those of the
  # series they are once split, which only the write's answer names.
  defp other_entries(:following, _original, updated, _sequence) when unanswered(updated), do: []

  defp other_entries(_scope, original, updated, sequence) do
    original
    |> SeriesIdentity.moved_entries(updated)
    |> IcalMethod.sequenced(:event_updated, sequence)
  end

  # Guests holding the same entries share an email. Only an entry the record
  # says a guest holds is theirs: one whose holders are not known may be of a
  # date they were never on.
  defp by_held_entries(absent, others) do
    absent
    |> Enum.group_by(fn address ->
      Enum.filter(others, &(address in List.wrap(Map.get(&1, :held_by))))
    end)
    |> Map.delete([])
  end

  defp own_email([], _original, _updated, _own, _others), do: []

  defp own_email(guests, original, updated, own, others),
    do: [%{to: guests, before: original, event: updated, entry: own, others: others}]

  defp absent_email({entries, guests}, original, updated) do
    entry = next_due(entries)

    %{
      to: guests,
      before: at(original, SeriesIdentity.moved(entry, updated, original)),
      event: at(updated, entry),
      entry: entry,
      others: List.delete(entries, entry)
    }
  end

  # The first entry still to come, or the last one when all are over.
  defp next_due(entries) do
    now = Clock.utc_now()
    entries = Enum.sort_by(entries, &instant(&1.start), DateTime)
    Enum.find(entries, List.last(entries), &DateTime.after?(instant(&1.end), now))
  end

  defp instant(%Date{} = date), do: DateTime.new!(date, ~T[00:00:00])
  defp instant(%DateTime{} = at), do: at

  # `event` as the occurrence `entry` stands for.
  defp at(event, %{start: %Date{} = from, end: to}) do
    Map.merge(event, %{
      all_day: true,
      start_date: from,
      end_date: to,
      start_at: nil,
      end_at: nil
    })
  end

  defp at(event, %{start: %DateTime{} = from, end: to}) do
    Map.merge(event, %{
      all_day: false,
      start_date: nil,
      end_date: nil,
      start_at: from,
      end_at: to
    })
  end

  defp schedule_each(emails, context) do
    Enum.reduce_while(emails, :ok, fn email, :ok ->
      case schedule(email, context) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp schedule(%{before: before, event: event, entry: entry} = email, context) do
    %{
      event_uid: Map.get(event, :uid),
      ical_uid: entry.uid,
      other_entries: SeriesIdentity.to_arg(email.others),
      integration_id: Map.get(event, :calendar_integration_id),
      attendee_emails: email.to,
      before_title: Map.get(before, :summary) || Map.get(before, :title),
      before_location: Map.get(before, :location),
      before_description: Map.get(before, :description),
      before_video_link: Map.get(before, :video_link) || Map.get(before, :attendee_video_url),
      before_start_at: Map.get(before, :start_at) || Map.get(before, :start_time),
      before_end_at: Map.get(before, :end_at) || Map.get(before, :end_time),
      before_start_date: iso_date(Map.get(before, :start_date)),
      before_end_date: iso_date(Map.get(before, :end_date)),
      sequence: entry.sequence,
      event: EventSnapshot.to_arg(event)
    }
    |> Map.merge(context)
    |> EmailScheduler.schedule_event_update_notification()
  end

  defp iso_date(%Date{} = date), do: Date.to_iso8601(date)
  defp iso_date(_none), do: nil

  # What the emails sent is recorded, so a later one, or a cancellation, finds
  # it once the series' rows are gone. A split leaves the edited occurrence in
  # a series of its own, which only the write's answer names.
  defp record(:following, updated, _own, _others) when unanswered(updated), do: :ok

  defp record(_scope, updated, {own, guests}, others) do
    if guests != [], do: SeriesEntries.record(updated, [own], {:sent, guests})
    SeriesEntries.record(updated, others, :holders)
  end
end
