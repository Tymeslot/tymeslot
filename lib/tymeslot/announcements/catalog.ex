defmodule Tymeslot.Announcements.Catalog do
  @moduledoc """
  Core's canonical source of feature announcements. Add a new entry every time
  a noteworthy user-facing feature ships.

  User-facing content (`title`, `body`, `bullets`, `cta_label`) is translated
  through the `onboarding` gettext domain — the same domain that owns the modal
  chrome. Because `list/0` resolves these `dgettext/2` calls when it runs, and it
  runs on connected dashboard mount with the request locale already set, each
  user sees announcements in their own language. Every new string added here
  must be translated into all supported locales or the gettext completeness test
  fails.

  The `:key` MUST be globally unique and never change after release — it is the
  identity used in `user_seen_announcements`, and unlike the copy it is not a
  translatable string.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Announcements.Announcement

  @new_themes_published_at ~U[2026-11-02 00:00:00Z]
  @new_themes_expires_at ~U[2026-12-02 00:00:00Z]

  @meeting_polls_published_at ~U[2026-10-23 00:00:00Z]
  @meeting_polls_expires_at ~U[2026-11-22 00:00:00Z]

  @spanish_published_at ~U[2026-11-02 00:00:00Z]
  @spanish_expires_at ~U[2026-12-02 00:00:00Z]

  # set at release
  @paid_group_sessions_published_at ~U[2026-11-18 00:00:00Z]
  # set at release
  @paid_group_sessions_expires_at ~U[2026-12-18 00:00:00Z]

  @recurring_bookings_published_at ~U[2026-11-17 00:00:00Z]
  @recurring_bookings_expires_at ~U[2026-12-17 00:00:00Z]

  @calendar_redesign_published_at ~U[2026-11-13 00:00:00Z]
  @calendar_redesign_expires_at ~U[2026-12-13 00:00:00Z]

  # set at release
  @metrics_dashboard_published_at ~U[2026-12-19 00:00:00Z]
  # set at release
  @metrics_dashboard_expires_at ~U[2027-01-18 00:00:00Z]

  # set at release
  @errors_dashboard_published_at ~U[2026-12-19 00:00:00Z]
  # set at release
  @errors_dashboard_expires_at ~U[2027-01-18 00:00:00Z]

  @spec list() :: [Announcement.t()]
  def list do
    # One builder per announcement keeps this ordered list trivial and each
    # entry's translatable copy readable in isolation.
    [
      metrics_dashboard(),
      errors_dashboard(),
      paid_group_sessions(),
      recurring_bookings(),
      calendar_redesign(),
      spanish(),
      new_themes(),
      meeting_polls()
    ]
  end

  defp metrics_dashboard do
    %Announcement{
      key: "metrics_dashboard",
      audience: :instance_admins,
      title: dgettext("onboarding", "A live metrics dashboard for your instance"),
      body:
        dgettext(
          "onboarding",
          "As an admin, you can now watch how your Tymeslot instance is doing: response and " <>
            "database query times, memory, background jobs, calendar syncs, bookings and more, " <>
            "as live charts. They start empty and fill in while the page is open. You'll " <>
            "find the Metrics button in Admin Settings."
        ),
      published_at: @metrics_dashboard_published_at,
      expires_at: @metrics_dashboard_expires_at
    }
  end

  defp errors_dashboard do
    %Announcement{
      key: "errors_dashboard",
      audience: :instance_admins,
      title: dgettext("onboarding", "See the errors your instance has recorded"),
      body:
        dgettext(
          "onboarding",
          "When something goes wrong, Tymeslot records it, and as an admin you can now look " <>
            "through those errors yourself. Errors of the same kind are grouped, with a stack " <>
            "trace and when each last happened. Resolve one you have dealt with, or mute a " <>
            "known one to stop its alerts. You'll find the Errors button in Admin Settings."
        ),
      published_at: @errors_dashboard_published_at,
      expires_at: @errors_dashboard_expires_at
    }
  end

  defp paid_group_sessions do
    %Announcement{
      key: "paid_group_sessions",
      title: dgettext("onboarding", "Charge for your group sessions"),
      body:
        dgettext(
          "onboarding",
          "A group meeting type can now take payment. Set a price and each person pays for " <>
            "their own spot when they book, including any guests they bring. Their spot is " <>
            "held while they pay, and if you cancel the session, everyone still booked can " <>
            "be refunded in full."
        ),
      cta_label: dgettext("onboarding", "Read the docs"),
      cta_docs_slug: "payments",
      published_at: @paid_group_sessions_published_at,
      expires_at: @paid_group_sessions_expires_at
    }
  end

  defp recurring_bookings do
    %Announcement{
      key: "recurring_bookings",
      title: dgettext("onboarding", "Book a whole course of sessions at once"),
      body:
        dgettext(
          "onboarding",
          "Clients can now book a series in one go: the same time every week or month, or a " <>
            "set of sessions at times they choose. Each session is a normal booking with its " <>
            "own reminders and links, and a series can be paid upfront. Turn it on for each " <>
            "meeting type, under Series."
        ),
      image_path: "/images/announcements/recurring-bookings.svg",
      cta_label: dgettext("onboarding", "Read the docs"),
      cta_docs_slug: "recurring-bookings",
      published_at: @recurring_bookings_published_at,
      expires_at: @recurring_bookings_expires_at
    }
  end

  defp calendar_redesign do
    %Announcement{
      key: "calendar_redesign",
      title: dgettext("onboarding", "Your dashboard calendar, redesigned"),
      body:
        dgettext(
          "onboarding",
          "We've redesigned the calendar from the ground up: a fresh look, a clearer layout " <>
            "with more room for your week, and quicker ways to plan, create and change your " <>
            "meetings. Have a look around, or read the docs for a tour of everything that's new."
        ),
      image_path: "/images/announcements/calendar-redesign.svg",
      cta_label: dgettext("onboarding", "Read the docs"),
      cta_docs_slug: "dashboard-calendar",
      published_at: @calendar_redesign_published_at,
      expires_at: @calendar_redesign_expires_at
    }
  end

  defp spanish do
    %Announcement{
      key: "spanish_language",
      title: dgettext("onboarding", "Tymeslot now speaks Spanish"),
      body:
        dgettext(
          "onboarding",
          "Your dashboard, booking pages and every email are now available in Spanish. " <>
            "Tymeslot follows your browser's language, or you can choose one yourself in " <>
            "Account Settings. People who book you see booking pages and confirmations in " <>
            "their own language too."
        ),
      image_path: "/images/announcements/spanish.svg",
      published_at: @spanish_published_at,
      expires_at: @spanish_expires_at
    }
  end

  defp new_themes do
    %Announcement{
      key: "new_themes_folio_paper",
      title: dgettext("onboarding", "Two new booking page themes: Folio and Paper"),
      body:
        dgettext(
          "onboarding",
          "Folio introduces you before anyone picks a time: a cover image, your portrait, " <>
            "headline and bio, in serif type on one continuous page. Paper does the opposite: " <>
            "one calm card in the colour palette you choose, light or dark, and the time " <>
            "and details on a single screen. Open the Theme page to preview either on your own " <>
            "booking page before you switch."
        ),
      image_path: "/images/announcements/new-themes.svg",
      published_at: @new_themes_published_at,
      expires_at: @new_themes_expires_at
    }
  end

  defp meeting_polls do
    %Announcement{
      key: "meeting_polls",
      title: dgettext("onboarding", "Polls that invite, confirm and keep you posted"),
      body:
        dgettext(
          "onboarding",
          "A poll can be open, so anyone with the link asks for a voting link by email, or " <>
            "invite-only. You can be emailed as votes arrive. After sending you can change " <>
            "the deadline, add times, resend an invitation and remove people; reminders go to " <>
            "invited people who haven't voted. The meeting a poll confirms is yours: everyone " <>
            "on it is a guest, and only you can move or cancel it."
        ),
      image_path: "/images/announcements/meeting-polls.svg",
      cta_label: dgettext("onboarding", "Read the docs"),
      cta_docs_slug: "meeting-polls",
      published_at: @meeting_polls_published_at,
      expires_at: @meeting_polls_expires_at
    }
  end
end
