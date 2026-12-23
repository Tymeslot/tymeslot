defmodule TymeslotWeb.Themes.Shared.BookingLocation do
  @moduledoc """
  Socket-state orchestration for the booking form's location picker.

  A meeting type offering one location has nothing to ask, so the picker is
  not rendered and the single option is simply the answer. Two or more and
  the booker chooses; a phone option can additionally ask them for their own
  number, a video option listing several providers asks which one, and an
  in-person option listing several saved venues asks which venue. A single
  video location with several providers, or a single in-person location with
  several venues, is itself a choice, so the picker shows for it too. So does
  a single phone location asking for the booker's number, with only the
  number field in it: a submission cannot complete without that answer.

  A single in-person location with at most one venue asks nothing, but the
  booking step still states it (`stated_location?/1`): its venue's name and
  address, or the note that the address is arranged after booking
  (`arranged_after_booking?/1`).

  The committed choice lives in `:selected_location_id` (and, for a video
  option, `:selected_video_id`; for an in-person option, `:selected_venue_id`),
  and the booking submission reads it from there. Only those ids cross the
  wire: everything the choice means (the location string, its kind, which
  video integration the room is created on, which venue it is at) is derived
  server-side from the host's own stored option by
  `Tymeslot.MeetingTypes.resolve_location/2`, so a forged id resolves to a
  location the host already offers rather than one the booker invented.

  The client-side check here is for fast feedback only. `resolve_location/2`
  re-derives everything from the meeting type on submission regardless of
  what these assigns say.

  ## On a reschedule

  The picker opens on the location, and the venue, the meeting already has,
  not the host's first, and the booker can move it. A meeting type with a
  single location that asks nothing still asks nothing, and then no choice is
  submitted at all
  (`submitted_option_id/1`): with nothing shown, nothing the booker did can
  have meant "move it", even when the host has since replaced the location
  the meeting was booked against.

  The venue follows the same rule within the meeting's own location
  (`:reschedule_location`). When the meeting's venue is no longer offered
  (deleted, or dropped from its location), or it was booked without one,
  the picker opens with no venue chosen and nothing is submitted until the
  booker picks one (`:venue_picked`): a time-only reschedule keeps the
  meeting at the address it was booked for. Until then the page states that
  kept location, as the meeting stores it (`kept_location/1`), rather than
  whatever the location now offers, so it never promises an address the
  reschedule will not write. Choosing another location is itself a move, so
  there the venue the picker shows is submitted.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 3]

  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.MeetingTypes.LocationSelection
  alias Tymeslot.Venues

  @doc "Initial assigns for the location picker, set once at scheduling mount."
  @spec assign_defaults(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_defaults(socket) do
    socket
    |> assign(:location_options, [])
    |> assign(:location_video_choices, %{})
    |> assign(:location_venue_choices, %{})
    |> assign(:selected_location_id, nil)
    |> assign(:selected_video_id, nil)
    |> assign(:selected_venue_id, nil)
    |> assign(:venue_picked, false)
    |> assign(:reschedule_location, nil)
    |> assign(:booked_location, nil)
    |> assign(:location_phone, "")
    |> assign(:location_error, nil)
  end

  @doc """
  Loads the meeting type's locations and preselects one.

  The first option is preselected rather than leaving the choice blank: the
  booker can always change it, and a form that cannot be submitted until an
  invisible default is filled in is a worse first impression than one that
  opens on the host's preferred location. The same goes for the provider of
  a video option and the venue of an in-person one.

  A selection the booker has already made survives a re-entry into the step,
  which is what makes going back to the calendar and returning non-destructive.

  `current`, on a reschedule, is the meeting's own choice
  (`%{option_id: …, phone: …, video_integration_id: …, venue_id: …}`), which
  opens the picker there instead of on the first option. A choice the meeting
  type no longer offers falls back to the first option like any other.
  """
  @spec assign_for_meeting_type(Phoenix.LiveView.Socket.t(), map() | nil, map() | nil) ::
          Phoenix.LiveView.Socket.t()
  def assign_for_meeting_type(socket, meeting_type, current \\ nil) do
    options = MeetingTypes.location_options(meeting_type)
    ids = Enum.map(options, & &1.id)

    selected =
      Enum.find([socket.assigns[:selected_location_id], current[:option_id]], &(&1 in ids)) ||
        List.first(ids)

    socket
    |> assign(:location_options, options)
    |> assign(:location_video_choices, MeetingTypes.location_video_choices(meeting_type))
    |> assign(
      :location_venue_choices,
      MeetingTypes.location_venue_choices(meeting_type, socket.assigns[:content_locale])
    )
    |> assign(:selected_location_id, selected)
    |> assign(:location_phone, seeded_phone(socket.assigns[:location_phone], current))
    |> assign(:location_error, nil)
    |> assign(:reschedule_location, reschedule_location(current))
    |> assign_selected_video([socket.assigns[:selected_video_id], current[:video_integration_id]])
    |> assign_selected_venue(socket.assigns)
  end

  # The meeting's own option and venue on a reschedule, which the venue
  # picker returns to and `submitted_venue_id/1` compares against.
  defp reschedule_location(%{} = current) do
    %{
      option_id: current[:option_id],
      venue_id: current[:venue_id],
      location: current[:location],
      address_to_arrange: current[:address_to_arrange] == true
    }
  end

  defp reschedule_location(nil), do: nil

  # The provider the video picker opens on: the first of `preferred` the
  # chosen option offers (the booker's own earlier pick, then the meeting's
  # on a reschedule), else the option's first. Nil when the chosen option is
  # not a video call.
  defp assign_selected_video(socket, preferred) do
    ids = Enum.map(video_choices(socket.assigns), & &1.id)
    assign(socket, :selected_video_id, Enum.find(preferred, &(&1 in ids)) || List.first(ids))
  end

  # The venue the venue picker opens on, among those the chosen option
  # offers: the venue the booker picked (`before` is the assigns being
  # replaced), then the meeting's own on a reschedule, then the one shown
  # before, else the option's first. Nil when the option offers no venue.
  #
  # It counts as picked (see `submitted_venue_id/1`) when it is the booker's
  # pick or the meeting's own venue; a fallback never does. Within the
  # meeting's own location on a reschedule a fallback is not even shown: the
  # meeting stays where it is until the booker picks a venue.
  defp assign_selected_venue(socket, before) do
    picked = if before[:venue_picked] == true, do: before[:selected_venue_id]
    meeting_venue_id = socket.assigns[:reschedule_location][:venue_id]
    ids = Enum.map(venue_choices(socket.assigns), & &1.id)

    selected =
      Enum.find([picked, meeting_venue_id, before[:selected_venue_id]], &(&1 in ids)) ||
        List.first(ids)

    venue_picked = not is_nil(selected) and selected in [picked, meeting_venue_id]

    socket
    |> assign(
      :selected_venue_id,
      if(venue_picked or not own_location?(socket.assigns), do: selected)
    )
    |> assign(:venue_picked, venue_picked)
  end

  # Whether a reschedule's picker is on the location the meeting is at.
  defp own_location?(%{
         is_rescheduling: true,
         reschedule_location: %{option_id: id},
         selected_location_id: id
       })
       when is_binary(id),
       do: true

  defp own_location?(_assigns), do: false

  # A number the booker has typed this session wins over the one on the
  # meeting, for the same reason the selection does.
  defp seeded_phone(phone, %{phone: stored}) when phone in [nil, ""] and is_binary(stored),
    do: stored

  defp seeded_phone(phone, _current), do: phone || ""

  @doc "Applies one of the picker's relayed events to the socket."
  @spec apply_event(
          Phoenix.LiveView.Socket.t(),
          :select_location | :select_video_provider | :select_venue | :location_phone,
          term()
        ) :: Phoenix.LiveView.Socket.t()
  def apply_event(socket, :select_location, id), do: choose(socket, id)
  def apply_event(socket, :select_video_provider, id), do: choose_video(socket, id)
  def apply_event(socket, :select_venue, id), do: choose_venue(socket, id)
  def apply_event(socket, :location_phone, value), do: set_phone(socket, value)

  @doc "Records the booker's choice."
  @spec choose(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def choose(socket, id) do
    if Enum.any?(socket.assigns[:location_options] || [], &(&1.id == id)) do
      socket
      |> assign(:selected_location_id, id)
      |> assign(:location_error, nil)
      |> assign_selected_video([socket.assigns[:selected_video_id]])
      |> assign_selected_venue(socket.assigns)
    else
      socket
    end
  end

  @doc "Records the video provider the booker picked within the chosen option."
  @spec choose_video(Phoenix.LiveView.Socket.t(), String.t() | integer()) ::
          Phoenix.LiveView.Socket.t()
  def choose_video(socket, id) do
    case Enum.find(video_choices(socket.assigns), &(to_string(&1.id) == to_string(id))) do
      nil -> socket
      choice -> assign(socket, :selected_video_id, choice.id)
    end
  end

  @doc "Records the venue the booker picked within the chosen option."
  @spec choose_venue(Phoenix.LiveView.Socket.t(), String.t() | integer()) ::
          Phoenix.LiveView.Socket.t()
  def choose_venue(socket, id) do
    case Enum.find(venue_choices(socket.assigns), &(to_string(&1.id) == to_string(id))) do
      nil ->
        socket

      choice ->
        socket
        |> assign(:selected_venue_id, choice.id)
        |> assign(:venue_picked, true)
    end
  end

  @doc """
  Takes back the choice the browser sent with the booking form after a
  reconnect, which mounts the page afresh on the preselected location
  (`Components.LocationField` keeps the choice in the form): `sent` holds
  `"location_id"`, `"location_video_id"`, `"location_venue_id"` and, where
  the location asked for it, `"location_phone"`.

  Only what the meeting type still offers is taken, and nothing within a
  location it no longer does. A venue the picker already shows is left as it
  is, since the browser cannot tell the picker's own default from a pick, and
  on a reschedule only a pick may move the meeting (see the module doc).
  """
  @spec restore(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def restore(socket, %{"location_id" => id} = sent) when is_binary(id) do
    case choose(socket, id) do
      %{assigns: %{selected_location_id: ^id}} = chosen ->
        chosen
        |> restore_with(sent["location_video_id"], &choose_video/2)
        |> restore_with(sent["location_venue_id"], &restore_venue/2)
        |> restore_with(sent["location_phone"], &set_phone/2)

      _not_offered ->
        socket
    end
  end

  def restore(socket, _sent), do: socket

  defp restore_with(socket, value, fun) when is_binary(value), do: fun.(socket, value)
  defp restore_with(socket, _not_sent, _fun), do: socket

  defp restore_venue(socket, id) do
    if to_string(socket.assigns[:selected_venue_id]) == id,
      do: socket,
      else: choose_venue(socket, id)
  end

  @doc """
  The providers the booker can pick between for the chosen option, or `[]`
  when it is not a video call.
  """
  @spec video_choices(map()) :: [map()]
  def video_choices(assigns) do
    Map.get(assigns[:location_video_choices] || %{}, assigns[:selected_location_id], [])
  end

  @doc "Whether the chosen option asks the booker which video provider to use."
  @spec video_choice_required?(map()) :: boolean()
  def video_choice_required?(assigns), do: length(video_choices(assigns)) > 1

  @doc """
  The venues the chosen option offers, or `[]` when it is not in person or
  offers none.
  """
  @spec venue_choices(map()) :: [Venues.choice()]
  def venue_choices(assigns) do
    Map.get(assigns[:location_venue_choices] || %{}, assigns[:selected_location_id], [])
  end

  @doc "Whether the chosen option asks the booker which venue."
  @spec venue_choice_required?(map()) :: boolean()
  def venue_choice_required?(assigns), do: length(venue_choices(assigns)) > 1

  @doc "Tracks the number as the booker types it."
  @spec set_phone(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def set_phone(socket, value) do
    socket
    |> assign(:location_phone, to_string(value))
    |> assign(:location_error, nil)
  end

  @doc """
  Whether the booking form should render the picker at all: only when there
  is something to ask, a choice between locations, between the providers of
  a video location, or between the venues of an in-person one, or the
  booker's own number for a phone location that wants it, on a new booking
  and a reschedule alike.
  """
  @spec choice_required?(map()) :: boolean()
  def choice_required?(assigns) do
    phone_required?(assigns) or
      LocationSelection.choice_required?(
        assigns[:location_options] || [],
        assigns[:location_video_choices],
        assigns[:location_venue_choices]
      )
  end

  @doc """
  The option id a submission carries.

  On a reschedule, only a choice the booker was actually shown: a hidden
  picker's default would otherwise move a meeting whose host has replaced its
  location since it was booked. See the module doc.
  """
  @spec submitted_option_id(map()) :: String.t() | nil
  def submitted_option_id(assigns) do
    if assigns[:is_rescheduling] == true and not choice_required?(assigns),
      do: nil,
      else: assigns[:selected_location_id]
  end

  @doc """
  The video provider a submission carries: the booker's pick within the
  chosen option, or nil when the option is not a video call or nothing was
  submitted for it. The server honours it only if the option lists it.
  """
  @spec submitted_video_id(map()) :: integer() | nil
  def submitted_video_id(assigns) do
    if submitted_option_id(assigns) && video_choices(assigns) != [],
      do: assigns[:selected_video_id]
  end

  @doc """
  The venue a submission carries: the booker's pick within the chosen
  option, or nil when the option offers no venue or nothing was submitted
  for it. The server honours it only if the option still offers it.

  On a new booking that is whatever the picker shows, its default included,
  and so it is on a reschedule to another location, which is a move the
  booker made. Within the meeting's own location it is only a venue the
  booker picked, or the meeting's own that the picker opened on: the
  default the picker fell back to, when the meeting's venue is no longer
  offered, would otherwise move the meeting to a venue nobody chose. See the
  module doc.
  """
  @spec submitted_venue_id(map()) :: integer() | nil
  def submitted_venue_id(assigns) do
    if submitted_option_id(assigns) && venue_choices(assigns) != [] && venue_chosen?(assigns),
      do: assigns[:selected_venue_id]
  end

  defp venue_chosen?(%{is_rescheduling: true} = assigns) do
    assigns[:venue_picked] == true or
      assigns[:selected_location_id] != assigns[:reschedule_location][:option_id]
  end

  defp venue_chosen?(_assigns), do: true

  @doc "The option currently chosen, or nil when there is nothing to choose."
  @spec selected(map()) :: LocationOption.t() | nil
  def selected(assigns) do
    Enum.find(assigns[:location_options] || [], &(&1.id == assigns[:selected_location_id]))
  end

  @doc "The venue currently chosen within the chosen option, or nil."
  @spec selected_venue(map()) :: Venues.choice() | nil
  def selected_venue(assigns) do
    Enum.find(venue_choices(assigns), &(&1.id == assigns[:selected_venue_id]))
  end

  @doc "Whether the chosen location asks the booker for their phone number."
  @spec phone_required?(map()) :: boolean()
  def phone_required?(assigns) do
    match?(%LocationOption{kind: :phone, collect_from_guest: true}, selected(assigns))
  end

  @doc """
  Records where the meeting a submission wrote is, for the confirmation.

  The page's own state says what the booker asked for; the server may have
  placed the meeting elsewhere (a venue deleted, or dropped from its
  location, while the page was open), so an in-person confirmation states
  what was written instead.
  """
  @spec assign_booked(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def assign_booked(socket, meeting) do
    assign(socket, :booked_location, %{
      location_kind: Map.get(meeting, :location_kind),
      location: Map.get(meeting, :location),
      address_to_arrange: Map.get(meeting, :address_to_arrange) == true
    })
  end

  # The written location of an in-person booking, once there is one, a
  # default label read in the visitor's language.
  defp booked_in_person(assigns) do
    with true <- in_person?(assigns),
         %{location_kind: :in_person} = booked <- assigns[:booked_location] do
      %{booked | location: MeetingTypes.display_location(booked.location, :in_person)}
    else
      _not_booked_in_person -> nil
    end
  end

  @doc """
  Whether this booking's in-person location has no venue, so the page says
  the address will be arranged after booking. False when nothing is being
  submitted, as on a reschedule that asked nothing: that meeting keeps the
  location it has. On a reschedule that keeps the meeting where it is
  (`kept_location/1`), it is whatever the meeting records.
  """
  @spec arranged_after_booking?(map()) :: boolean()
  def arranged_after_booking?(assigns) do
    case booked_in_person(assigns) || kept_location(assigns) do
      %{address_to_arrange: arranged} ->
        arranged

      nil ->
        not is_nil(shown_option_id(assigns)) and in_person?(assigns) and
          venue_choices(assigns) == []
    end
  end

  @doc """
  The location a reschedule keeps, as the meeting stores it
  (`%{location: …, address_to_arrange: …}`, a default label read in the
  visitor's language), or nil when the submission places the meeting afresh.

  That is a reschedule on the meeting's own in-person location with no venue
  submitted, or with the meeting's own venue submitted: the server writes
  nothing about the location then (`Tymeslot.Bookings.RescheduleLocation`),
  so the meeting keeps its address, its venue and its arranged-after-booking
  flag, whatever the location offers today, and even when the host has
  since edited that venue's address.
  """
  @spec kept_location(map()) :: %{location: String.t() | nil, address_to_arrange: boolean()} | nil
  def kept_location(
        %{is_rescheduling: true, reschedule_location: %{option_id: id} = kept} = assigns
      )
      when is_binary(id) do
    if submitted_option_id(assigns) == id and in_person?(assigns) and
         submitted_venue_id(assigns) in [nil, kept[:venue_id]],
       do: %{
         location: MeetingTypes.display_location(kept[:location], :in_person),
         address_to_arrange: kept[:address_to_arrange] == true
       }
  end

  def kept_location(_assigns), do: nil

  @doc """
  Whether the booking step states a single in-person location that asks
  nothing, with its venue or the arranged-after-booking note.
  """
  @spec stated_location?(map()) :: boolean()
  def stated_location?(assigns) do
    not is_nil(shown_option_id(assigns)) and not choice_required?(assigns) and
      in_person?(assigns)
  end

  defp in_person?(assigns), do: match?(%LocationOption{kind: :in_person}, selected(assigns))

  # The option the page states. On a group participant's seat move it is the
  # type's one location even though none is submitted: a group type's
  # location is fixed in advance, so the spot moves to a slot held there, and
  # the page says where, as it does for a new booking.
  defp shown_option_id(%{reschedule_seat_token: token} = assigns) when is_binary(token),
    do: assigns[:selected_location_id]

  defp shown_option_id(assigns), do: submitted_option_id(assigns)

  @doc """
  The chosen location as one line, for the confirmation screen: the chosen
  venue's `Tymeslot.Venues.display/1` for an in-person location with one,
  otherwise the option's own line.

  Once an in-person booking is written (`assign_booked/2`) it is the location
  the meeting records. A reschedule that keeps the meeting where it is shows
  the location the meeting stores (`kept_location/1`).

  Nil when there is nothing to show: an ad-hoc booking with no meeting type,
  or a reschedule that asked nothing, whose location is the original
  meeting's and not this session's picker state.
  """
  @spec chosen_display(map()) :: String.t() | nil
  def chosen_display(assigns) do
    cond do
      is_nil(shown_option_id(assigns)) -> nil
      booked = booked_in_person(assigns) -> booked.location
      kept = kept_location(assigns) -> kept.location
      venue_choices(assigns) != [] -> submitted_venue_display(assigns)
      option = selected(assigns) -> with_provider(option, assigns)
      true -> nil
    end
  end

  defp submitted_venue_display(assigns) do
    with id when is_integer(id) <- submitted_venue_id(assigns),
         %{} = venue <- selected_venue(assigns) do
      Venues.display(venue)
    else
      _nothing_submitted -> nil
    end
  end

  # The provider is named only when the booker picked it: with one on offer
  # it adds nothing the option's label does not already say.
  defp with_provider(option, assigns) do
    display = LocationSelection.display(option, assigns[:location_phone])

    case video_choice_required?(assigns) &&
           Enum.find(video_choices(assigns), &(&1.id == assigns[:selected_video_id])) do
      %{name: name} -> "#{display} (#{name})"
      _none -> display
    end
  end

  @doc """
  Whether the picker has an answer a submission can be built from.

  Read by the booking step before it shows its "verifying" state as well as
  by `validate/1`, so the button and the guard can never disagree about what
  counts as answered.
  """
  @spec complete?(map()) :: boolean()
  def complete?(assigns) do
    not (phone_required?(assigns) and blank?(assigns[:location_phone]))
  end

  @doc """
  Checks the picker before a submission is dispatched.

  Returns the socket unchanged when the choice is complete, or
  `{:error, socket}` with `:location_error` set when the chosen location
  asks for a number the booker has not given.
  """
  @spec validate(Phoenix.LiveView.Socket.t()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, Phoenix.LiveView.Socket.t()}
  def validate(socket) do
    if complete?(socket.assigns) do
      {:ok, socket}
    else
      {:error,
       assign(
         socket,
         :location_error,
         dgettext("booking", "Enter the number we should call you on.")
       )}
    end
  end

  defp blank?(value), do: value |> to_string() |> String.trim() == ""
end
