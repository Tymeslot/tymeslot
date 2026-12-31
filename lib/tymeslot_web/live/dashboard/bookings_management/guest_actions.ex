defmodule TymeslotWeb.Dashboard.BookingsManagement.GuestActions do
  @moduledoc """
  Adding guests to a booking that already exists.

  The host's own path, which is why the meeting type's `allow_guests` is not
  consulted: that setting governs the public booking form. `Bookings.CreateAdHoc`
  makes the same distinction when a host books on someone's behalf.

  Ownership, the meeting's state and the cap are all enforced again by
  `Guests.invite_for_organizer/3` when the host confirms; the checks here only
  decide what the dialog offers. Mail is left to `Meetings.Guests` and the
  email job: every guest carries its
  own `confirmation_sent_at`, so a guest added now is invited and the guests
  already there are not written to again.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 3]

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.HostManaged
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Validation.AddressList
  alias TymeslotWeb.Hooks.ModalHook
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Live.Shared.RateLimit

  require Logger

  @doc """
  Splits what the host typed into candidate guests, each an address and the
  name typed with it (`Name <address>`, as a contact suggestion fills it in),
  read by `Tymeslot.Validation.AddressList`.

  Accepts the separators a person actually reaches for when listing
  colleagues — newlines, commas, semicolons and, between bare addresses,
  plain spaces — because the field is free text rather than a list of
  inputs. Validation, de-duplication and the cap belong to `Meetings.Guests`;
  this only decides where one guest ends and the next begins.
  """
  @spec parse_guests(String.t() | nil) :: [AddressList.entry()]
  def parse_guests(raw) do
    raw
    |> AddressList.split()
    |> Enum.flat_map(fn entry ->
      if String.contains?(entry, "<"),
        do: [entry],
        else: String.split(entry, [" ", "\t"], trim: true)
    end)
    |> Enum.map(&AddressList.parse_entry/1)
  end

  @doc """
  Opens the dialog for the booking `meeting_id` names, if the signed-in user
  organises it and it still takes guests.

  The meeting is read fresh rather than taken from the list, so the guests it
  shows are the guests it has — a card rendered before someone else added one
  would otherwise offer a stale count. A booking that has since disappeared,
  or that the user does not organise, simply reloads the list.
  """
  @spec open(Phoenix.LiveView.Socket.t(), binary(), (Phoenix.LiveView.Socket.t() ->
                                                       Phoenix.LiveView.Socket.t())) ::
          Phoenix.LiveView.Socket.t()
  def open(socket, meeting_id, reload) when is_function(reload, 1) do
    with {:ok, meeting} <-
           Meetings.get_meeting_for_organizer(meeting_id, socket.assigns.current_user.id),
         true <- Guests.invitations_open?(meeting) do
      # The guest list is fetched rather than taken off the meeting: this row
      # is read fresh, and nothing preloads its guests, which silently read
      # as "none" — and so as a full meeting with no room left.
      socket
      |> assign(:staged_guests, [])
      |> assign(:guest_stage_error, nil)
      |> assign(:guest_stage_input, "")
      |> assign(:add_guests_existing, Guests.list_for_meeting(meeting.id))
      |> ModalHook.show_modal(:add_guests, meeting)
    else
      false ->
        Flash.error(closed_message())
        reload.(socket)

      {:error, :not_found} ->
        reload.(socket)
    end
  end

  @doc """
  Puts an address on the list the dialog is building, without inviting anyone
  yet.

  Addresses are collected one at a time, as they are everywhere else in the
  app. Pasting several at once still works — `parse_guests/1` splits them —
  because a host copying a line out of an email should not have to take it
  apart by hand.

  An address that is not valid, the booker's own, one already on the meeting
  or already staged, and any past the meeting's remaining room are refused,
  and a flash says why, as Quick Add does, rather than leaving the host to
  wonder where the address went. Validity is `Guests.valid_email?/1`, the rule
  `Guests.invite_for_organizer/3` applies, so an address staged here is never
  dropped on confirm.
  """
  @spec stage(Phoenix.LiveView.Socket.t(), map(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def stage(socket, meeting, raw_email) do
    existing = existing(socket)
    taken = Enum.map(existing, &normalize(&1.email))

    {staged, refusals} =
      raw_email
      |> parse_guests()
      |> Enum.reduce({staged(socket), []}, fn guest, {staged, refusals} ->
        taken = taken ++ Enum.map(staged, & &1.email)

        case check_guest(guest.email, meeting, taken, room(existing) - length(staged)) do
          :ok -> {staged ++ [named(guest)], refusals}
          {:error, message} -> {staged, [message | refusals]}
        end
      end)

    socket
    |> assign(:staged_guests, staged)
    |> assign(:guest_stage_error, refusal_message(refusals))
    |> assign(:guest_stage_input, if(refusals == [], do: "", else: raw_email))
  end

  defp refusal_message([]), do: nil
  defp refusal_message(refusals), do: refusals |> Enum.reverse() |> Enum.uniq() |> Enum.join(" ")

  # The reasons, and their wording, follow Quick Add's
  # (`CreateFormState.check_extra_guest/3`), so the host is told the same
  # thing wherever they invite someone.
  defp check_guest(email, meeting, taken, room) do
    cond do
      not Guests.valid_email?(email) ->
        {:error,
         dgettext("dashboard_bookings", "%{email} is not a valid email address.", email: email)}

      # On a meeting the host manages the attendee is only its first guest,
      # who booked nothing: they are among the guests already invited below.
      not HostManaged.managed?(meeting) and email == normalize(meeting.attendee_email) ->
        {:error,
         dgettext("dashboard_bookings", "%{email} booked this meeting and is already invited.",
           email: email
         )}

      email in taken ->
        {:error, dgettext("dashboard_bookings", "%{email} is already invited.", email: email)}

      room <= 0 ->
        {:error, dgettext("dashboard_bookings", "No more guests can be added to this meeting.")}

      true ->
        :ok
    end
  end

  defp normalize(nil), do: ""
  defp normalize(email), do: email |> String.trim() |> String.downcase()

  # A name no guest could be given is left off rather than refusing the
  # address with it, which is the part that matters.
  defp named(guest),
    do: if(AddressList.valid_name?(guest), do: guest, else: %{guest | name: nil})

  @doc "Takes an address back off the list before it is sent."
  @spec unstage(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def unstage(socket, email) do
    assign(socket, :staged_guests, Enum.reject(staged(socket), &(&1.email == email)))
  end

  @doc "How many more guests a meeting with `existing` guests can take."
  @spec room([map()]) :: non_neg_integer()
  def room(existing), do: max(Guests.max_guests() - length(existing), 0)

  defp staged(socket), do: Map.get(socket.assigns, :staged_guests) || []
  defp existing(socket), do: Map.get(socket.assigns, :add_guests_existing) || []

  @doc """
  Handles the dialog's submission: closes it, invites, and reloads the list so
  the card shows the new guests. Rate limited per host, since every address
  entered here is sent an email.

  The caller reaches this through `ModalHook.with_modal_data/3`, so a
  duplicate submit (a double click, or Enter twice before the button
  disables) finds the modal data already cleared and never gets here.
  """
  @spec confirm(Phoenix.LiveView.Socket.t(), map(), (Phoenix.LiveView.Socket.t() ->
                                                       Phoenix.LiveView.Socket.t())) ::
          Phoenix.LiveView.Socket.t()
  def confirm(socket, meeting, reload) when is_function(reload, 1) do
    RateLimit.with_rate_limit(
      RateLimiter.check(:dashboard_add_guests, socket.assigns.current_user.id),
      socket,
      fn ->
        staged = staged(socket)

        socket
        |> ModalHook.hide_modal(:add_guests)
        |> assign(:staged_guests, [])
        |> assign(:add_guests_existing, [])
        |> invite(meeting, staged)
        |> reload.()
      end,
      reply: :socket
    )
  end

  @doc """
  Invites `candidates` to `meeting` on behalf of the signed-in user.

  Returns the socket with a flash describing what happened. Nothing is sent
  synchronously: the email job does the work, so a slow mail server cannot
  hold up the dashboard.
  """
  @spec invite(Phoenix.LiveView.Socket.t(), map(), [Guests.entry()]) ::
          Phoenix.LiveView.Socket.t()
  def invite(socket, meeting, candidates) do
    user_id = socket.assigns.current_user.id

    case Guests.invite_for_organizer(meeting.id, user_id, candidates) do
      {:ok, []} ->
        Flash.info(nothing_added_message(candidates))
        socket

      {:ok, added} ->
        Logger.info("Guests added to meeting",
          meeting_id: meeting.id,
          added: length(added)
        )

        Flash.info(
          dngettext(
            "dashboard_bookings",
            "Guest invited.",
            "%{count} guests invited.",
            length(added)
          )
        )

        socket

      {:error, :full} ->
        Flash.error(
          dgettext(
            "dashboard_bookings",
            "This meeting already has the maximum of %{count} guests.",
            count: Guests.max_guests()
          )
        )

        socket

      {:error, :closed} ->
        Flash.error(closed_message())
        socket

      {:error, {:sending_limit, message}} ->
        Flash.error(message)
        socket

      {:error, :not_found} ->
        socket

      {:error, reason} ->
        Logger.error("Adding guests failed",
          meeting_id: meeting.id,
          reason: LogFormat.reason(reason)
        )

        Flash.error(dgettext("dashboard_bookings", "Those guests could not be added."))
        socket
    end
  end

  defp closed_message do
    dgettext(
      "dashboard_bookings",
      "Guests can no longer be added to this meeting: it has started, been cancelled, or is being rescheduled."
    )
  end

  # An empty result is not a failure: either nothing was a usable address, or
  # every address was already on the meeting. Saying which is the difference
  # between "check the spelling" and "they already have it".
  defp nothing_added_message([]) do
    dgettext("dashboard_bookings", "Enter at least one email address.")
  end

  defp nothing_added_message(_candidates) do
    dgettext("dashboard_bookings", "Those addresses are already invited, or are not valid.")
  end
end
