defmodule TymeslotWeb.MeetingRequestLive do
  @moduledoc """
  Where a host answers a booking request from the link in their email.

  Reachable without a session, because the point is to answer from a phone in
  the ten seconds after reading the mail. Authorisation is the signed token
  (`Tymeslot.Meetings.ApprovalToken`), which names both the meeting and the
  organiser it was issued for; a token whose organiser no longer matches the
  meeting is refused.

  ## Nothing happens on load

  The `intent` query parameter preselects Approve or Decline but never acts.
  Mail security products and link-preview crawlers fetch every URL in an
  inbound message, so a page that approved as a side effect of being loaded
  would fill hosts' calendars with meetings they never saw. The decision is a
  `phx-click`, which arrives over the LiveView socket and no crawler sends.

  Answering twice is safe: `Tymeslot.Meetings.Approval` resolves the race in
  the database, and the loser is shown what actually happened rather than an
  error.
  """

  use TymeslotWeb, :live_view
  use Gettext, backend: TymeslotWeb.Gettext
  # The host answers here, on the admin surface, in their own language.
  use TymeslotWeb.Gettext.Audience, :host

  require Logger

  alias Tymeslot.BookingSeries
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings.Approval
  alias Tymeslot.Meetings.ApprovalToken
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Security.RateLimiter
  alias TymeslotWeb.Helpers.ClientIP
  alias TymeslotWeb.Live.Shared.RateLimit
  alias TymeslotWeb.MeetingRequestLive.View

  @impl Phoenix.LiveView
  def render(assigns), do: View.page(assigns)

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, dgettext("dashboard_booking_requests", "Booking request"))
     |> assign(:decline_reason, "")
     |> assign(:token, nil)
     |> assign(:choosing, :approve)
     |> assign(:meeting, nil)
     |> assign(:series_sessions, nil)
     |> assign(:state, :invalid)}
  end

  # The token read and the meeting fetch it drives are both database reads
  # (`ApprovalToken.verify/1`, then `load_request/2`), so they wait for the
  # connected render rather than running again on the disconnected static one
  # a plain HTTP GET already triggered.
  @impl Phoenix.LiveView
  def handle_params(%{"token" => token} = params, _uri, socket) do
    socket =
      socket
      |> assign(:token, token)
      |> assign(:choosing, intent_from(params))

    socket = if connected?(socket), do: load_request(socket, token), else: socket

    {:noreply, socket}
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # `?intent=decline` opens the page with the decline note already showing, so
  # a host who has decided does not have to hunt for it. It is a starting
  # position, not a decision.
  defp intent_from(%{"intent" => "decline"}), do: :decline
  defp intent_from(_params), do: :approve

  defp load_request(socket, token) do
    case ApprovalToken.verify(token) do
      {:ok, meeting} ->
        assign(socket,
          meeting: meeting,
          state: state_for(meeting),
          series_sessions: series_sessions(meeting)
        )

      {:error, reason} ->
        Logger.info("Rejected booking request link", reason: LogFormat.reason(reason))
        assign(socket, meeting: nil, state: :invalid, series_sessions: nil)
    end
  end

  # A session of a series request is answered with every other session of
  # it (`Tymeslot.BookingSeries.Approval`), so the page lists them all while
  # it is open, and its outcome speaks of all of them once answered, also
  # when the page is opened (or reconnects) after the answer.
  defp series_sessions(meeting) do
    loaded = BookingSeries.with_request_sessions(meeting)
    BookingSeries.request_sessions(loaded) || BookingSeries.sessions_requested_with(loaded)
  end

  # `:declined` is the host's own refusal and nothing else. `Approval.declined?/1`
  # owns that question: `status == :cancelled` does not answer it, since the
  # invitee can withdraw a held request themselves, and neither does
  # `approval_resolved_at`, which an approval stamps as well — a meeting the
  # host approved and later cancelled would otherwise be shown to the invitee
  # as having been refused. A completed meeting or a legacy
  # `reschedule_requested` row has no accurate message here either, so
  # everything but a genuine decline falls back to the same "not currently
  # answerable" wording used for an unrecognised token, rather than borrowing
  # the decline copy.
  #
  # `:lapsed` is a request whose answer deadline has passed while the row is
  # still `:awaiting_approval`: the window between the deadline and the
  # expiry sweep (or a losing race against it) actually running. Telling it
  # apart from `:awaiting` keeps the page from showing a past deadline as if
  # it were still ahead, and from offering Approve/Decline on a request that
  # is already effectively closed.
  defp state_for(meeting) do
    cond do
      MeetingState.awaiting_approval?(meeting) and MeetingState.approval_deadline_passed?(meeting) ->
        :lapsed

      MeetingState.awaiting_approval?(meeting) ->
        :awaiting

      meeting.status == :confirmed ->
        :approved

      meeting.status == :expired ->
        :expired

      Approval.declined?(meeting) ->
        :declined

      true ->
        :invalid
    end
  end

  @impl Phoenix.LiveView
  def handle_event("choose", %{"intent" => intent}, socket) do
    {:noreply, assign(socket, :choosing, if(intent == "decline", do: :decline, else: :approve))}
  end

  def handle_event("approve", _params, socket) do
    {:noreply, answer(socket, socket.assigns.meeting, &Approval.approve/1, :approved)}
  end

  # `reason` comes from the submitted form, not a live-tracked assign: the
  # decline note is only read once, at submission, so there is nothing to
  # keep in sync on every keystroke.
  def handle_event("decline", params, socket) do
    reason = params |> Map.get("reason", "") |> sanitize_reason()

    {:noreply, answer(socket, socket.assigns.meeting, &Approval.decline(&1, reason), :declined)}
  end

  # PostgreSQL rejects a null byte even though it is valid UTF-8, and this
  # reason is free text a host can paste from anywhere. Params are attacker
  # shaped, not form shaped: `reason[x]=y` arrives as a map, so anything that
  # is not a binary is treated as no reason at all rather than raising out of
  # `String.replace/3`.
  defp sanitize_reason(reason) when is_binary(reason),
    do: String.replace(reason, "\x00", "")

  defp sanitize_reason(_reason), do: ""

  # No held request to act on — a bad token, or the owner check in
  # `load_request/2` failed — so the page is already showing the invalid
  # state. Nothing to rate-limit or answer.
  defp answer(socket, nil, _action, _success_state), do: socket

  defp answer(socket, meeting, action, success_state) do
    RateLimit.with_rate_limit(
      RateLimiter.check(:meeting_approval, ClientIP.get(socket)),
      socket,
      fn -> apply_answer(socket, meeting, action, success_state) end,
      message:
        dgettext("dashboard_booking_requests", "Too many attempts. Try again in a moment."),
      flash: :socket,
      reply: :socket
    )
  end

  # The meeting in the assigns was read once, when the page connected, and the
  # click can arrive hours later. The invitee can move a held request in the
  # meantime (`Tymeslot.Bookings.Reschedule` returns it to the gate with a
  # fresh `approval_requested_at`, start time and deadline), and the guarded
  # transition only tests the status — so answering the stale struct would
  # confirm a time the host never saw, or, when the request they *did* see has
  # since had its deadline pass, expire the new live request through
  # `Approval.approve/1`'s own deadline check.
  #
  # Re-verifying the token is what settles it: the token is bound to the
  # `approval_requested_at` it was issued against
  # (`Tymeslot.Meetings.ApprovalToken`), so a re-requested booking fails
  # verification as `:stale` exactly as a link from the previous request
  # would, and the answer runs against the row as it stands now rather than
  # against the copy on screen.
  defp apply_answer(socket, meeting, action, success_state) do
    case current_request(socket.assigns.token, meeting) do
      {:ok, current} -> run_answer(socket, current, action, success_state)
      # The meeting is gone or its host is unavailable (account pending
      # deletion): nothing "has changed", so the page just shows the
      # unrecognised-link state.
      {:error, :not_found} -> assign(socket, meeting: nil, state: :invalid)
      {:error, _reason} -> stale_request(socket)
    end
  end

  defp current_request(token, %{id: meeting_id}) do
    case ApprovalToken.verify(token) do
      {:ok, %{id: ^meeting_id} = current} -> {:ok, current}
      {:ok, _other_meeting} -> {:error, :meeting_mismatch}
      {:error, _reason} = error -> error
    end
  end

  # The link no longer answers anything, so the page shows what an
  # unrecognised link shows. The flash says why this one stopped working,
  # which "link not recognised" alone would not: the request the host is
  # looking at has been replaced by a newer one, and their inbox holds the
  # link that answers it.
  defp stale_request(socket) do
    socket
    |> assign(meeting: nil, state: :invalid)
    |> put_flash(
      :error,
      dgettext(
        "dashboard_booking_requests",
        "This request has changed since this page was opened, so it can no longer be answered here. Open the most recent request email to answer it."
      )
    )
  end

  defp run_answer(socket, meeting, action, success_state) do
    case action.(meeting) do
      {:ok, updated} ->
        assign(socket, meeting: updated, state: success_state)

      # Somebody — the host in another tab, or the expiry sweep — got there
      # first. Show them where the request actually ended up.
      {:error, :not_awaiting_approval} ->
        socket
        |> load_request(socket.assigns.token)
        |> put_flash(
          :info,
          dgettext("dashboard_booking_requests", "This request had already been answered.")
        )

      {:error, :meeting_started} ->
        socket
        |> assign(:state, :too_late)
        |> put_flash(
          :error,
          dgettext("dashboard_booking_requests", "This meeting's start time has already passed.")
        )

      # Another booking took the slot while this request was held, and the
      # partial unique index refused the confirmation
      # (`MeetingTransitionQueries.transition_from_awaiting_approval/2`). The request is
      # still awaiting an answer, so it is reloaded rather than resolved: the
      # host can still decline it, and approving is what has become
      # impossible.
      {:error, :slot_taken} ->
        socket
        |> load_request(socket.assigns.token)
        |> put_flash(
          :error,
          dgettext(
            "dashboard_booking_requests",
            "That time has since been booked by somebody else, so this request can no longer be approved."
          )
        )

      # Nothing was saved (e.g. an approval whose confirmation could not be
      # scheduled rolled back), so the request is still open to answer again.
      {:error, _reason} ->
        socket
        |> load_request(socket.assigns.token)
        |> put_flash(
          :error,
          dgettext("dashboard_booking_requests", "Please wait a moment and try again.")
        )
    end
  end
end
