defmodule TymeslotWeb.Themes.Shared.PaymentReturn do
  @moduledoc """
  Authorisation and lookup for the post-Stripe-Checkout return pages.

  `Shared.PaymentReturnLive.Processing` and `.Cancelled` serve
  `/themes/<slug>/payment-processing/<id>` and `/themes/<slug>/payment-cancelled/<id>`
  for every theme; this module holds their cross-cutting checks (theme slug,
  meeting lookup, theme match, session id match) so the LiveViews stay
  focused on rendering.

  Returns `{:ok, %{meeting:, payment:, profile:}}` only when:

    * the meeting exists,
    * the host's profile booking_theme (the booking page's, for a meeting
      booked through one) matches the URL slug (host can't be tricked into
      sending attendees down the wrong theme),
    * a `booking_payment` row for the meeting exists,
    * the `session_id` query param matches the stored
      `provider_checkout_id` (prevents cross-meeting probing).
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Phoenix.Component
  alias Phoenix.LiveView
  alias Phoenix.PubSub
  alias Tymeslot.BookingPages
  alias Tymeslot.Bookings.RedirectParams
  alias Tymeslot.BookingSeries
  alias Tymeslot.ContentTranslations
  alias Tymeslot.Demo
  alias Tymeslot.Invitations
  alias Tymeslot.MeetingPayments
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.MeetingPayments.Checkout
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias Tymeslot.ThemeCustomizations
  alias TymeslotWeb.Live.Scheduling.OrganizerHelpers
  alias TymeslotWeb.Themes.Core.Registry, as: ThemeRegistry
  alias TymeslotWeb.Themes.Shared.EventHandlers
  alias TymeslotWeb.Themes.Shared.LocalizationHelpers
  alias TymeslotWeb.Themes.Shared.PathHandlers

  @type ctx :: %{
          meeting: Tymeslot.Meetings.MeetingSchema.t(),
          payment: MeetingPayments.booking_payment(),
          profile: Tymeslot.Profiles.ProfileSchema.t()
        }

  @spec authorize(
          meeting_id :: String.t(),
          theme_slug :: String.t(),
          session_id :: String.t() | nil
        ) :: {:ok, ctx()} | {:error, atom()}
  defp authorize(meeting_id, theme_slug, session_id) do
    with {:ok, meeting, profile} <- organizer_for_meeting(meeting_id, theme_slug),
         {:ok, payment} <- get_payment(meeting_id),
         :ok <- validate_session(session_id, payment) do
      {:ok, %{meeting: meeting, payment: payment, profile: profile}}
    end
  end

  @doc """
  Resolves a meeting + rebook path for the cancellation page (no session_id
  match — the attendee may arrive here from any state, including
  before checkout completed).

  `rebook_path` points back to the meeting type's booking page so the
  attendee can try again, falling back to the host's overview page (or `/`
  when the host has no public username); see `rebook/3` for a meeting
  booked through an invitation, which `guest?` decides: whether the visitor
  proved they came back from this meeting's checkout
  (`Checkout.returned_from_checkout?/2`).
  """
  @spec lookup_for_cancel(meeting_id :: String.t(), theme_slug :: String.t(), guest? :: boolean()) ::
          {:ok,
           %{
             meeting: Tymeslot.Meetings.MeetingSchema.t(),
             profile: Tymeslot.Profiles.ProfileSchema.t(),
             rebook_path: String.t() | nil,
             invitation_held: boolean(),
             invitation_withheld: boolean()
           }}
          | {:error, atom()}
  def lookup_for_cancel(meeting_id, theme_slug, guest?) do
    with {:ok, meeting, profile} <- organizer_for_meeting(meeting_id, theme_slug) do
      {:ok, Map.merge(%{meeting: meeting, profile: profile}, rebook(profile, meeting, guest?))}
    end
  end

  @doc """
  Where the attendee can try again: `rebook_path`, `invitation_held` and
  `invitation_withheld`.

  A meeting booked through an invitation goes back with the invitation's
  token (`Invitations.retry_token/1`), since its type books only on one.
  The token is a capability, so it is offered only to a visitor who proved
  they are the meeting's guest (`guest?`: a matching checkout session id, or
  the cancel URL's signed return token); anyone else holding only the
  meeting id gets no way back (`rebook_path: nil`,
  `invitation_withheld: true`) and is pointed to the invitation they were
  sent. While the meeting still awaits its payment it holds the invitation,
  which the booking page would refuse as used, so there is no path yet
  (`rebook_path: nil`, `invitation_held: true`); the hold ends when the
  checkout lapses, which the payment topic announces (`:expired`), and the
  page asks again then.
  """
  @spec rebook(Tymeslot.Profiles.ProfileSchema.t(), Meeting.t(), boolean()) :: %{
          rebook_path: String.t() | nil,
          invitation_held: boolean(),
          invitation_withheld: boolean()
        }
  def rebook(profile, meeting, guest?) do
    case {Invitations.retry_token(meeting), guest?} do
      {:none, _guest?} ->
        %{
          rebook_path: booking_path(profile, meeting),
          invitation_held: false,
          invitation_withheld: false
        }

      {_held_or_token, false} ->
        %{rebook_path: nil, invitation_held: false, invitation_withheld: true}

      {:held, true} ->
        %{rebook_path: nil, invitation_held: true, invitation_withheld: false}

      {{:ok, token}, true} ->
        path = PathHandlers.with_query(booking_path(profile, meeting), %{"invite" => token})
        %{rebook_path: path, invitation_held: false, invitation_withheld: false}
    end
  end

  @doc """
  Assigns the organiser's customisation for the page's theme, as the booking
  page loads it (`Customization.Helpers.assign_theme_customization/3`):
  `:theme_tokens`, the `%Tokens{}` the theme's spec builds from the saved
  customisation or from its defaults. Every theme hands them to the shell
  its booking page uses, so the attendee comes back from Stripe to the
  booking page's own background and palette.

  Called on the connected mount, once the meeting's organiser is known: the
  dead render reads no data, so it has no customisation
  (`no_customization/1`).
  """
  @spec assign_customization(LiveView.Socket.t(), Tymeslot.Profiles.ProfileSchema.t()) ::
          LiveView.Socket.t()
  def assign_customization(socket, profile) do
    theme_id = socket.assigns.theme_id
    customization = Demo.get_theme_customization(ThemeCustomizations.scope_for(profile), theme_id)

    Component.assign(socket, :theme_tokens, ThemeCustomizations.tokens(theme_id, customization))
  end

  @doc """
  Assigns the organiser's profile (`:organizer_profile`, which a theme's page
  shell may draw) and the legal links the page's footer shows
  (`:legal_links`, `Profiles.public_legal_links/1`: the organiser's own, else
  the instance defaults), in the page's language (`assign_language/3`).
  Called on the connected mount, once the meeting's organiser is known.
  """
  @spec assign_organizer(LiveView.Socket.t(), Tymeslot.Profiles.ProfileSchema.t(), Meeting.t()) ::
          LiveView.Socket.t()
  def assign_organizer(socket, profile, meeting) do
    socket = assign_language(socket, profile, meeting)

    Component.assign(socket,
      organizer_profile: ContentTranslations.localise(profile, socket.assigns.content_locale),
      legal_links: Profiles.public_legal_links(profile)
    )
  end

  @doc """
  Assigns the page's language on the dead render, so the first paint is
  already in it and its switcher lists only the languages the organiser
  offers: the meeting and its organiser are looked up for that alone, and
  nothing else of theirs is shown before the connected mount has authorised
  the visitor. A meeting not found leaves the page as the locale hook set it;
  the connected mount sends the visitor away.
  """
  @spec assign_dead_render_language(LiveView.Socket.t(), String.t(), String.t()) ::
          LiveView.Socket.t()
  def assign_dead_render_language(socket, meeting_id, theme_slug) do
    case organizer_for_meeting(meeting_id, theme_slug) do
      {:ok, meeting, profile} -> assign_language(socket, profile, meeting)
      {:error, _reason} -> socket
    end
  end

  @doc """
  Assigns the page's language by the booking page's rule
  (`OrganizerHelpers.assign_page_language/3`): the visitor's own pick, else
  the language the meeting was booked in, else the browser's, among the
  languages the organiser offers, so the attendee comes back from Stripe in
  a language the booking page offers. `:offered_locales` restricts the
  switcher alike. A pick the organiser does not offer gives the original;
  when the URL's own `?locale=` asked for it, the page reloads with
  `?locale=` naming the original.
  """
  @spec assign_language(LiveView.Socket.t(), Tymeslot.Profiles.ProfileSchema.t(), Meeting.t()) ::
          LiveView.Socket.t()
  def assign_language(socket, profile, meeting) do
    socket = OrganizerHelpers.assign_page_language(socket, profile, meeting.attendee_locale)

    if socket.assigns.stale_locale_param,
      do:
        LiveView.redirect(socket, external: build_path_with_locale(socket, socket.assigns.locale)),
      else: socket
  end

  @doc """
  Assigns no organiser: the dead render's, before any data is read. Its
  legal links are nil, so the footer renders nothing until the connected
  mount knows the organiser; the first paint never shows a link that is not
  theirs, such as an instance default they have replaced.
  """
  @spec no_organizer(LiveView.Socket.t()) :: LiveView.Socket.t()
  def no_organizer(socket),
    do: Component.assign(socket, organizer_profile: nil, legal_links: nil)

  @doc "Assigns no customisation: the dead render's, before any data is read."
  @spec no_customization(LiveView.Socket.t()) :: LiveView.Socket.t()
  def no_customization(socket),
    do: Component.assign(socket, :theme_tokens, nil)

  @doc """
  Assigns the language switcher's state: `:language_dropdown_open`, which a
  theme shell needs to draw the switcher, and the page's own address (its
  `path` and the `query` it must keep, such as `session_id`), which a locale
  change redirects back to (`build_path_with_locale/2`). Both renders get
  it, so the switcher is there from the first paint.
  """
  @spec assign_language_switcher(LiveView.Socket.t(), String.t(), map()) :: LiveView.Socket.t()
  def assign_language_switcher(socket, path, query) do
    Component.assign(socket, language_dropdown_open: false, locale_return: {path, query})
  end

  @doc """
  The language switcher's events (`toggle_language_dropdown`,
  `close_language_dropdown`, `change_locale`), as the booking pages handle
  them (`EventHandlers`): a locale change is a full redirect to this page.
  """
  @spec handle_language_event(String.t(), map(), LiveView.Socket.t()) ::
          {:noreply, LiveView.Socket.t()}
  def handle_language_event("toggle_language_dropdown", _params, socket),
    do: EventHandlers.handle_toggle_language_dropdown(socket)

  def handle_language_event("close_language_dropdown", _params, socket),
    do: EventHandlers.handle_close_language_dropdown(socket)

  def handle_language_event("change_locale", %{"locale" => locale}, socket),
    do: EventHandlers.handle_change_locale(socket, locale, __MODULE__)

  def handle_language_event(_event, _params, socket), do: {:noreply, socket}

  @doc "This page's address with `?locale=` set, for a locale change's redirect."
  @spec build_path_with_locale(LiveView.Socket.t(), String.t()) :: String.t()
  def build_path_with_locale(socket, locale) do
    {path, query} = socket.assigns.locale_return
    path <> "?" <> URI.encode_query(Map.put(query, "locale", locale))
  end

  @doc """
  A page's path from its URL segments, each escaped: the meeting id, or the
  segments after the page (`["seat", hold_id]` for a seat's page).
  """
  @spec page_path(String.t(), String.t(), String.t() | [String.t()]) :: String.t()
  def page_path(theme_slug, page, segments) do
    "/" <>
      Enum.map_join(["themes", theme_slug, page | List.wrap(segments)], "/", &escape_segment/1)
  end

  defp escape_segment(segment), do: URI.encode(segment, &URI.char_unreserved?/1)

  @doc """
  The path of the booking page `meeting` was booked through, with no
  invitation token: the host's page, or the booking page it came through,
  and its meeting type when that still exists.
  """
  @spec booking_path(Tymeslot.Profiles.ProfileSchema.t() | nil, Meeting.t()) :: String.t()
  def booking_path(profile, meeting) do
    case PathHandlers.meeting_booking_path(profile, meeting) do
      "/" -> "/"
      path -> with_type_slug(path, meeting_type_slug(meeting))
    end
  end

  defp with_type_slug(path, nil), do: path
  defp with_type_slug(path, slug), do: path <> "/" <> slug

  defp meeting_type_slug(%{meeting_type_id: id, organizer_user_id: user_id})
       when is_integer(id) and is_integer(user_id) do
    case MeetingTypes.get_meeting_type(id, user_id) do
      %{} = meeting_type -> MeetingTypes.effective_slug(meeting_type)
      _missing -> nil
    end
  end

  defp meeting_type_slug(_meeting), do: nil

  @doc """
  Resolves the URL's theme slug and assigns `:theme_id` and `:theme_module`.

  The scheduling root layout reads `:theme_id` to choose the theme's
  stylesheet and class, so this runs on the dead render too, before any data
  is read. An unknown slug is `{:error, :unknown_theme}`.
  """
  @spec assign_theme(LiveView.Socket.t(), String.t()) ::
          {:ok, LiveView.Socket.t()} | {:error, :unknown_theme}
  def assign_theme(socket, slug) do
    case ThemeRegistry.get_theme_by_slug(slug) do
      {:ok, theme} ->
        {:ok, Component.assign(socket, theme_id: theme.id, theme_module: theme.module)}

      {:error, :theme_not_found} ->
        {:error, :unknown_theme}
    end
  end

  @doc """
  Sends the attendee home with a generic flash, so the page never reveals
  which check failed.
  """
  @spec reject(LiveView.Socket.t()) :: LiveView.Socket.t()
  def reject(socket) do
    socket
    |> LiveView.put_flash(:error, dgettext("booking", "Payment not found."))
    |> LiveView.redirect(to: "/")
  end

  @doc """
  Mounts the payment-processing page. Authorises the meeting,
  subscribes to the payment topic, then reads meeting/payment state and
  assigns `:meeting`, `:payment`, `:organizer_profile` and `:legal_links`
  (`assign_organizer/3`; none on the dead render, `no_organizer/1`, which
  sets only the page's language, `assign_dead_render_language/3`),
  `:rebook_path` (where a failed checkout can start again) and the
  organiser's customisation (`assign_customization/2`) on success. On
  failure the socket is redirected to `/` with a generic flash so we never
  leak the failure mode to the attendee.

  Subscribes *before* reading state, not after: a `:paid` (or `:expired`)
  broadcast that lands between the read and the subscribe would otherwise
  never reach this process, leaving the page showing stale state with no
  further message to correct it.
  """
  @spec mount_payment_processing(
          params :: map(),
          socket :: LiveView.Socket.t(),
          theme_slug :: String.t()
        ) :: {:ok, LiveView.Socket.t()}
  def mount_payment_processing(%{"meeting_id" => meeting_id} = params, socket, theme_slug) do
    socket =
      socket
      |> assign_language_switcher(
        page_path(theme_slug, "payment-processing", meeting_id),
        Map.take(params, ["session_id", "from_embed"])
      )
      |> Component.assign(:from_embed, params["from_embed"] == "1")

    if LiveView.connected?(socket) do
      PubSub.subscribe(Tymeslot.PubSub, Checkout.payment_topic(meeting_id))

      case authorize(meeting_id, theme_slug, params["session_id"]) do
        {:ok, %{meeting: meeting, payment: payment, profile: profile}} ->
          socket =
            socket
            |> assign_customization(profile)
            |> assign_organizer(profile, meeting)
            |> Component.assign(loading: false, meeting: meeting, payment: payment)
            |> Component.assign(:series_count, BookingSeries.session_count(meeting))
            |> Component.assign(rebook(profile, meeting, true))
            |> redirect_when_booked()

          {:ok, socket}

        {:error, _reason} ->
          {:ok, reject(socket)}
      end
    else
      socket =
        socket
        |> assign_dead_render_language(meeting_id, theme_slug)
        |> no_customization()
        |> no_organizer()
        |> Component.assign(
          loading: true,
          meeting: nil,
          payment: nil,
          series_count: nil,
          rebook_path: nil,
          invitation_held: false,
          invitation_withheld: false
        )

      {:ok, socket}
    end
  end

  @doc """
  Re-reads the meeting and its payment after a PubSub broadcast on the
  payment topic (`:paid` from `CheckoutCompleted`, `:expired` from
  `FailAndExpire`), so the page renders what the webhook actually wrote.

  Re-fetches the meeting, not just the payment: paid does not always mean
  confirmed (a paid, approval-gated booking moves to `:awaiting_approval`),
  and a failed checkout expires the meeting rather than the payment alone,
  which frees an invitation it held, so the way back is asked again
  (`rebook/3`; the processing page's visitor proved their session id).
  """
  @spec refresh(LiveView.Socket.t()) :: LiveView.Socket.t()
  def refresh(socket) do
    payment = BookingPayments.payment_for_meeting(socket.assigns.meeting.id)

    socket =
      case Meetings.get_meeting(socket.assigns.meeting.id) do
        {:ok, meeting} ->
          socket
          |> Component.assign(:meeting, meeting)
          |> Component.assign(:series_count, BookingSeries.session_count(meeting))
          |> Component.assign(rebook(socket.assigns.organizer_profile, meeting, true))

        {:error, :not_found} ->
          socket
      end

    Component.assign(socket, :payment, payment)
  end

  @doc """
  Sends the attendee on to the meeting type's redirect address
  (`redirect_url`) once the payment has gone through and the booking stands
  (confirmed, or awaiting the organiser's approval), as the booking page
  does for an unpaid booking (`Shared.BookingSuccess`). Any other state, or
  a type with no address, leaves the page as it is.

  Not for a checkout started inside an embed (`from_embed=1` on the success
  URL, `MeetingPayments.CheckoutSessions`): the iframe waiting on the same
  payment tells the embedding page, which navigates, so this tab, opened
  from the iframe, stays put rather than redirect a second time. The marker
  only ever suppresses the redirect, so forging it gains nothing.

  Only the processing page calls this, after `authorize/3`: its visitor
  proved, by the checkout session id, that they are the booking's attendee,
  so the details a type passes along are their own. A paid type is never a
  group type, so the meeting's attendee is the booker. The UTM tags are the
  ones the booking stored, which it does only while booking analytics is
  on: this page is reached from Stripe, and the visitor's own landing URL
  is not in reach any more.
  """
  @spec redirect_when_booked(LiveView.Socket.t()) :: LiveView.Socket.t()
  def redirect_when_booked(%{assigns: %{from_embed: true}} = socket), do: socket

  def redirect_when_booked(%{assigns: %{meeting: %Meeting{} = meeting}} = socket) do
    booked? =
      outcome(socket.assigns.loading, socket.assigns.payment, meeting) in [
        :confirmed,
        :awaiting_approval
      ]

    case booked? && redirect_url(meeting) do
      url when is_binary(url) -> LiveView.redirect(socket, external: url)
      _stay -> socket
    end
  end

  def redirect_when_booked(socket), do: socket

  defp redirect_url(%Meeting{meeting_type_id: id, organizer_user_id: user_id} = meeting)
       when is_integer(id) and is_integer(user_id) do
    case MeetingTypes.get_meeting_type(id, user_id) do
      %{} = meeting_type ->
        RedirectParams.build(meeting_type, meeting, %{
          name: meeting.attendee_name,
          email: meeting.attendee_email,
          timezone: meeting.attendee_timezone,
          utm:
            Map.take(meeting, [:utm_source, :utm_medium, :utm_campaign, :utm_content, :utm_term]),
          custom_fields_snapshot: meeting.custom_fields_snapshot,
          custom_field_answers: meeting.custom_field_answers
        }).redirect_url

      _missing ->
        nil
    end
  end

  defp redirect_url(_meeting), do: nil

  @typedoc "What the return page should tell the attendee right now."
  @type outcome ::
          :loading
          | :failed
          | :awaiting_approval
          | :declined
          | :expired
          | :confirmed
          | :cancelled

  @typedoc """
  What a processing page shows: a meeting's `outcome/0`, or a seat's
  (`PaymentReturn.Seat.outcome/3`), which may also be `:moved`.
  """
  @type page_outcome :: outcome() | :moved

  @doc """
  Classifies the return page's state for a themed `render/1` `case`.

  The booking outcome is the domain's (`Checkout.checkout_outcome/2`);
  this only adds `:loading` for the disconnected render and shows a checkout
  still being processed the same way.
  """
  @spec outcome(loading :: boolean(), MeetingPayments.booking_payment() | nil, Meeting.t() | nil) ::
          outcome()
  def outcome(true, _payment, _meeting), do: :loading

  def outcome(false, payment, meeting) do
    case Checkout.checkout_outcome(payment, meeting) do
      :processing -> :loading
      outcome -> outcome
    end
  end

  @doc """
  The outcome a processing page's assigns show: the `:outcome` a seat's page
  assigns (`PaymentReturn.Seat.outcome/3`), else the meeting's (`outcome/3`).
  """
  @spec page_outcome(map()) :: page_outcome()
  def page_outcome(%{outcome: outcome}) when outcome != nil, do: outcome

  def page_outcome(assigns), do: outcome(assigns.loading, assigns.payment, assigns.meeting)

  @doc """
  Where an outcome leaves the booking, for the page's status mark: still
  waiting (on the payment, or on the organiser's approval), confirmed, or
  ended (it will not go ahead).
  """
  @spec progress(page_outcome()) :: :waiting | :confirmed | :ended
  def progress(outcome) when outcome in [:loading, :awaiting_approval], do: :waiting
  def progress(:confirmed), do: :confirmed
  def progress(_failed_or_ended), do: :ended

  @doc """
  Formats a gated meeting's approval deadline for the return page, or
  `nil` when there is none to show (an unpaid/ungated meeting, or one
  where the deadline field has not been backfilled).
  """
  @spec approval_deadline_text(Meeting.t()) :: String.t() | nil
  def approval_deadline_text(%{approval_deadline_at: %DateTime{}} = meeting) do
    LocalizationHelpers.format_meeting_datetime(
      meeting.approval_deadline_at,
      meeting.attendee_timezone
    )
  end

  def approval_deadline_text(_meeting), do: nil

  @doc """
  The meeting `meeting_id` and its organiser's profile (the booking page's,
  for a meeting booked through one), when that profile's theme is the one
  the URL's `theme_slug` names: `:meeting_not_found`, `:profile_not_found`
  or `:wrong_theme` otherwise. Shared with the seat pages
  (`PaymentReturn.Seat`).
  """
  @spec organizer_for_meeting(String.t(), String.t()) ::
          {:ok, Meeting.t(), Tymeslot.Profiles.ProfileSchema.t()} | {:error, atom()}
  def organizer_for_meeting(meeting_id, theme_slug) do
    with {:ok, meeting} <- get_meeting(meeting_id),
         {:ok, profile} <- get_profile(meeting),
         :ok <- validate_theme(profile, theme_slug) do
      {:ok, meeting, profile}
    end
  end

  defp get_meeting(id) do
    case Meetings.get_meeting(id) do
      {:ok, meeting} -> {:ok, meeting}
      {:error, :not_found} -> {:error, :meeting_not_found}
    end
  end

  defp get_profile(meeting) do
    case Profiles.get_profile(meeting.organizer_user_id) do
      nil -> {:error, :profile_not_found}
      # A booking made through a booking page returns in that page's theme.
      profile -> {:ok, BookingPages.for_meeting(profile, meeting)}
    end
  end

  # A theme id the catalogue does not know is served as the default theme, on
  # the booking page and in the checkout return URL alike, so it is checked
  # as the default here too.
  defp validate_theme(profile, slug) do
    if Atom.to_string(profile_theme_key(profile)) == slug,
      do: :ok,
      else: {:error, :wrong_theme}
  end

  defp profile_theme_key(%{booking_theme: theme_id}) when is_binary(theme_id) do
    case ThemeRegistry.id_to_key(theme_id) do
      {:ok, key} -> key
      {:error, :invalid_theme_id} -> ThemeRegistry.default_theme_key()
    end
  end

  defp profile_theme_key(_profile), do: ThemeRegistry.default_theme_key()

  defp get_payment(meeting_id) do
    case BookingPayments.payment_for_meeting(meeting_id) do
      nil -> {:error, :payment_not_found}
      payment -> {:ok, payment}
    end
  end

  @doc """
  Whether the success URL's `session_id` is the checkout session the
  payment was opened with, so a visitor holding only the meeting's or the
  hold's id cannot read its outcome.
  """
  @spec validate_session(String.t() | nil, MeetingPayments.booking_payment()) ::
          :ok | {:error, :missing_session | :session_mismatch}
  def validate_session(nil, _payment), do: {:error, :missing_session}

  def validate_session(provided, %{provider_checkout_id: stored})
      when is_binary(stored) do
    if provided == stored, do: :ok, else: {:error, :session_mismatch}
  end

  def validate_session(_provided, _payment), do: {:error, :session_mismatch}
end
