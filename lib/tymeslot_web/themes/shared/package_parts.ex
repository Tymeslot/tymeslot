defmodule TymeslotWeb.Themes.Shared.PackageParts do
  @moduledoc """
  A package's dates as its booking page shows them, where any other type has
  its calendar: every date in order with its start and end, how many there
  are, the seats left and the price of the whole package, or why it cannot be
  booked (`Tymeslot.Meetings.PackageDates.open?/3`).

  `load/4` is what `SessionList.load/3` answers for a package, and
  `package/1` what it draws. The markup is theme-neutral, styled by
  `assets/css/scheduling/shared/components/series.css`.
  """

  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  use TymeslotWeb.Components.CoreComponents, only: [icon: 1]

  alias Phoenix.LiveView.JS
  alias Tymeslot.Availability.SlotKey
  alias Tymeslot.Meetings.{PackageDates, PlannedSessions, Seats}
  alias TymeslotWeb.Themes.Shared.BookingText
  alias TymeslotWeb.Themes.Shared.Components.SeatBadge
  alias TymeslotWeb.Themes.Shared.LocalizationHelpers

  @nbsp <<0xA0::utf8>>

  @type status :: :open | :full | :closed | :past

  @type entry :: %{
          date: String.t(),
          time: String.t(),
          starts_at: DateTime.t(),
          ends_at: DateTime.t(),
          status: status(),
          open?: boolean()
        }

  @type reason :: :none | :ended | :started | :full | :closed | :unavailable

  @type t :: %{
          required(:entries) => [entry()],
          required(:ended?) => boolean(),
          required(:package) => %{
            type_id: integer(),
            open?: boolean(),
            reason: reason() | nil,
            seats: Seats.display() | nil,
            closes_at: DateTime.t() | nil
          },
          optional(:focus) => integer()
        }

  @doc """
  The dates of the package `meeting_type` in `timezone`, past ones included,
  and whether it can be booked. `offered?: false` is a package its host may
  not sell at the moment, which cannot be.
  """
  @spec load(map(), String.t(), DateTime.t(), keyword()) :: t()
  def load(meeting_type, timezone, now, opts \\ []) do
    sessions = PackageDates.sessions(meeting_type)
    seats_left = Seats.seats_left_by_meeting(sessions)
    entries = Enum.map(sessions, &entry(&1, seats_left[&1.id], timezone, now))

    open? = Keyword.get(opts, :offered?, true) and PackageDates.open?(sessions, seats_left, now)
    ended? = sessions != [] and Enum.all?(sessions, &(DateTime.compare(&1.end_time, now) != :gt))

    %{
      entries: entries,
      ended?: ended?,
      package: %{
        type_id: meeting_type.id,
        open?: open?,
        reason: if(not open?, do: reason(entries, ended?)),
        seats: if(open?, do: fewest_seats(sessions, seats_left, meeting_type)),
        closes_at: if(open?, do: first_close(sessions))
      }
    }
  end

  defp entry(session, seats_left, timezone, now) do
    {:ok, local} = LocalizationHelpers.to_attendee_datetime(session.start_time, timezone)
    status = status(session, seats_left, now)

    %{
      date: local |> DateTime.to_date() |> Date.to_iso8601(),
      time: SlotKey.format(local),
      starts_at: session.start_time,
      ends_at: session.end_time,
      status: status,
      open?: status == :open
    }
  end

  defp status(session, seats_left, now) do
    cond do
      DateTime.compare(session.start_time, now) != :gt -> :past
      seats_left < 1 -> :full
      not PlannedSessions.open?(session, now) -> :closed
      true -> :open
    end
  end

  defp reason([], _ended?), do: :none
  defp reason(_entries, true), do: :ended

  defp reason(entries, false) do
    statuses = Enum.map(entries, & &1.status)

    cond do
      :past in statuses -> :started
      :full in statuses -> :full
      :closed in statuses -> :closed
      true -> :unavailable
    end
  end

  # A booker needs a seat on every date, so the date with the fewest decides.
  defp fewest_seats(sessions, seats_left, meeting_type) do
    session = Enum.min_by(sessions, &seats_left[&1.id])

    SeatBadge.display(
      %{seats_left: seats_left[session.id], capacity: session.capacity},
      meeting_type
    )
  end

  defp first_close(sessions) do
    sessions
    |> Enum.map(& &1.registration_closes_at)
    |> Enum.reject(&is_nil/1)
    |> Enum.min(DateTime, fn -> nil end)
  end

  @doc "The heading over a package's dates, where another type asks for a time."
  @spec heading() :: String.t()
  def heading, do: dgettext("booking_sessions", "Check the dates")

  @doc "\"4 dates\", in the page's language."
  @spec dates_label(pos_integer()) :: String.t()
  def dates_label(count),
    do: dngettext("booking_sessions", "%{count} date", "%{count} dates", count)

  @doc """
  What a package shows where another type shows its length: its number of
  dates (`PackageDates.put_counts/1`), or just that it is a package.
  """
  @spec length_label(map()) :: String.t()
  def length_label(%{package_dates_count: count}) when is_integer(count) and count > 0,
    do: dates_label(count)

  def length_label(_meeting_type), do: dgettext("booking_sessions", "Package")

  @doc """
  One date with its start and end: "Monday 5 January, 10:00 – 11:00", naming
  the end's own day when it is a later one. The caller states the timezone
  once for the list, as for `LocalizationHelpers.format_meeting_datetime_compact/2`,
  which words the day and time unless `day_and_clock` does.
  """
  @spec span_label(
          DateTime.t(),
          DateTime.t(),
          String.t() | nil,
          (DateTime.t(), String.t() | nil -> String.t())
        ) :: String.t()
  def span_label(
        starts_at,
        ends_at,
        timezone,
        day_and_clock \\ &LocalizationHelpers.format_meeting_datetime_compact/2
      ) do
    {:ok, starts} = LocalizationHelpers.to_attendee_datetime(starts_at, timezone)
    {:ok, ends} = LocalizationHelpers.to_attendee_datetime(ends_at, timezone)

    finish =
      if DateTime.to_date(starts) == DateTime.to_date(ends),
        do: ends |> SlotKey.format() |> LocalizationHelpers.format_slot_label(),
        else: day_and_clock.(ends_at, timezone)

    day_and_clock.(starts_at, timezone) <> @nbsp <> "– " <> finish
  end

  attr :sessions, :map, required: true, doc: "`load/4`'s answer"
  attr :timezone, :string, required: true
  attr :meeting_type, :any, default: nil
  attr :currency, :string, default: nil
  attr :locale, :string, default: nil
  attr :class, :any, default: nil

  @doc "The package: its number of dates, seats and price, any notice, and every date."
  @spec package(map()) :: Phoenix.LiveView.Rendered.t()
  def package(assigns) do
    focus = assigns.sessions[:focus]

    assigns =
      assign(assigns,
        count: length(assigns.sessions.entries),
        info: assigns.sessions.package,
        focus: focus,
        # A new id mounts the section afresh, which is what moves the focus.
        id: if(focus, do: "package-dates-#{focus}", else: "package-dates"),
        price: BookingText.price_label(assigns.meeting_type, assigns.currency, assigns.locale)
      )

    ~H"""
    <section
      id={@id}
      class={["package-dates", @class]}
      aria-labelledby={"#{@id}-title"}
      tabindex="-1"
      phx-mounted={@focus && JS.focus()}
      data-testid="package"
    >
      <header class="package-dates__header">
        <h3 id={"#{@id}-title"} class="package-dates__title" data-testid="package-title">
          {title(@count)}
        </h3>
        <SeatBadge.seat_badge :if={@info.seats} display={@info.seats} />
      </header>

      <p :if={@info.open? and @price} class="package-dates__fact" data-testid="package-price">
        {dngettext(
          "booking_sessions",
          "%{price} for the %{count} date",
          "%{price} for all %{count} dates",
          @count,
          price: @price
        )}
      </p>
      <p :if={@info.closes_at} class="package-dates__fact" data-testid="package-closes">
        {dgettext("booking_sessions", "Registration until %{datetime}",
          datetime: LocalizationHelpers.format_meeting_datetime_compact(@info.closes_at, @timezone)
        )}
      </p>

      <%!-- Always on the page, so a package that fills up while it is open is announced. --%>
      <div role="status">
        <div
          :if={@info.reason}
          class="series-notice"
          data-testid="package-closed"
          data-reason={@info.reason}
        >
          <.icon name="hero-exclamation-triangle-mini" class="series-notice-icon" />
          <p class="series-notice-text">{notice(@info.reason)}</p>
        </div>
      </div>

      <ol :if={@sessions.entries != []} class="series-list" data-testid="package-dates">
        <li
          :for={{entry, position} <- Enum.with_index(@sessions.entries, 1)}
          class={["series-list__item", entry.status == :full && "series-list__item--unavailable"]}
          data-testid="package-date"
          data-status={entry.status}
        >
          <span class="series-list__position" aria-hidden="true">{position}</span>
          <span class="series-list__when">
            {span_label(entry.starts_at, entry.ends_at, @timezone)}
          </span>
          <span :if={not entry.open?} class="series-status series-status--unavailable">
            {status_label(entry.status)}
          </span>
        </li>
      </ol>
    </section>
    """
  end

  defp title(count) when count > 1,
    do:
      dngettext(
        "booking_sessions",
        "%{count} date, booked together",
        "%{count} dates, booked together",
        count
      )

  defp title(_none_or_one), do: dgettext("booking_sessions", "Dates")

  defp notice(:none), do: dgettext("booking_sessions", "No dates are planned at the moment.")
  defp notice(:ended), do: dgettext("booking_sessions", "This event has ended.")

  defp notice(:started),
    do:
      dgettext(
        "booking_sessions",
        "This package has already started, so it can no longer be booked."
      )

  defp notice(:full),
    do:
      dgettext(
        "booking_sessions",
        "This package is fully booked. Its dates are only booked together."
      )

  defp notice(:closed),
    do: dgettext("booking_sessions", "Registration for this package is closed.")

  defp notice(:unavailable),
    do: dgettext("booking_sessions", "This package can't be booked at the moment.")

  defp status_label(:full), do: dgettext("booking_sessions", "Fully booked")
  defp status_label(:closed), do: dgettext("booking_sessions", "Registration closed")
  defp status_label(:past), do: dgettext("booking_sessions", "Already passed")
end
