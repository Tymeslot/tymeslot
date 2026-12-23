defmodule TymeslotWeb.Themes.Shared.GuestBookingTest do
  use ExUnit.Case, async: true

  @moduletag :scheduling
  @moduletag :unit

  alias Tymeslot.Meetings.Guests
  alias TymeslotWeb.Themes.Shared.GuestBooking

  defp group_assigns(seats_left, extra \\ %{}) do
    Map.merge(
      %{
        meeting_type: %Tymeslot.MeetingTypes.MeetingTypeSchema{max_participants: 10},
        selected_time: "09:00",
        available_slots: [%{time: "09:00", seats_left: seats_left, capacity: 10}]
      },
      extra
    )
  end

  defp socket_with(assigns) do
    %Phoenix.LiveView.Socket{assigns: Map.put(assigns, :__changed__, %{})}
  end

  describe "seat_cap/1" do
    test "solo types keep the public page's default guest cap" do
      assigns = %{meeting_type: %Tymeslot.MeetingTypes.MeetingTypeSchema{max_participants: 1}}
      assert GuestBooking.seat_cap(assigns) == Guests.default_booking_limit()
    end

    test "a meeting type's own limit may go above the default, up to the overall limit" do
      above_default = Guests.default_booking_limit() + 5

      assigns = %{
        meeting_type: %Tymeslot.MeetingTypes.MeetingTypeSchema{
          max_participants: 1,
          max_guests_per_booking: above_default
        }
      }

      assert GuestBooking.seat_cap(assigns) == above_default
    end

    test "group types cap at seats_left minus the booker's own seat" do
      assert GuestBooking.seat_cap(group_assigns(4)) == 3
    end

    test "the flat cap still wins when plenty of seats remain" do
      assigns = %{
        meeting_type: %Tymeslot.MeetingTypes.MeetingTypeSchema{max_participants: 500},
        selected_time: "09:00",
        available_slots: [%{time: "09:00", seats_left: 400, capacity: 500}]
      }

      assert GuestBooking.seat_cap(assigns) == Guests.default_booking_limit()
    end

    test "the meeting type's own guest limit caps a solo booking" do
      assigns = %{
        meeting_type: %Tymeslot.MeetingTypes.MeetingTypeSchema{
          max_participants: 1,
          max_guests_per_booking: 2
        }
      }

      assert GuestBooking.seat_cap(assigns) == 2
    end

    test "a group booking takes the lower of the type's limit and the seats left" do
      limited = fn limit, seats_left ->
        %{
          meeting_type: %Tymeslot.MeetingTypes.MeetingTypeSchema{
            max_participants: 20,
            max_guests_per_booking: limit
          },
          selected_time: "09:00",
          available_slots: [%{time: "09:00", seats_left: seats_left, capacity: 20}]
        }
      end

      assert GuestBooking.seat_cap(limited.(2, 15)) == 2
      assert GuestBooking.seat_cap(limited.(5, 3)) == 2
    end

    test "last seat leaves no room for guests" do
      assert GuestBooking.seat_cap(group_assigns(1)) == 0
    end

    test "falls back to the flat cap when the selected slot is unknown" do
      assert GuestBooking.seat_cap(group_assigns(4, %{selected_time: "23:45"})) ==
               Guests.default_booking_limit()
    end
  end

  describe "cap_visible?/1" do
    test "solo types show the flat cap" do
      assigns = %{meeting_type: %Tymeslot.MeetingTypes.MeetingTypeSchema{max_participants: 1}}
      assert GuestBooking.cap_visible?(assigns)
    end

    test "a group slot that hides its count hides the cap" do
      refute GuestBooking.cap_visible?(group_assigns(6))
    end

    test "a group slot at or below the last-spots threshold shows the cap" do
      meeting_type = %Tymeslot.MeetingTypes.MeetingTypeSchema{
        max_participants: 10,
        last_spots_threshold: 6
      }

      assert GuestBooking.cap_visible?(group_assigns(6, %{meeting_type: meeting_type}))
      refute GuestBooking.cap_visible?(group_assigns(7, %{meeting_type: meeting_type}))
    end
  end

  describe "assign_seat_cap/1" do
    # A booker who added guests while the slot was roomy, then lost seats to
    # other bookers, used to carry all of them into every later slot: the
    # seat transaction refuses 1 + guests over capacity, so each smaller slot
    # bounced back as "no longer available" without ever mentioning guests.
    test "drops the guests a shrunken slot has no room for" do
      socket = socket_with(group_assigns(2, %{guest_emails: ~w(a@e.com b@e.com c@e.com)}))

      assert %{assigns: assigns} = GuestBooking.assign_seat_cap(socket)
      assert assigns.max_guests == 1
      assert assigns.guest_emails == ["a@e.com"]
      assert assigns.guest_error =~ "room for 1"
    end

    test "leaves a list that still fits untouched, with no notice" do
      socket = socket_with(group_assigns(4, %{guest_emails: ~w(a@e.com b@e.com)}))

      assert %{assigns: assigns} = GuestBooking.assign_seat_cap(socket)
      assert assigns.guest_emails == ~w(a@e.com b@e.com)
      assert is_nil(assigns.guest_error)
    end

    test "clears the list entirely when only the booker fits" do
      socket = socket_with(group_assigns(1, %{guest_emails: ~w(a@e.com)}))

      assert %{assigns: assigns} = GuestBooking.assign_seat_cap(socket)
      assert assigns.max_guests == 0
      assert assigns.guest_emails == []
    end

    # A broadcast that doesn't move this booker's own cap (they're nowhere
    # near it) used to still wipe out whatever error the add form was
    # showing — e.g. "Enter a valid email address" from a bad keystroke.
    test "does not clobber an in-flight validation error when the cap is unchanged" do
      socket =
        socket_with(
          group_assigns(4, %{
            guest_emails: ~w(a@e.com b@e.com),
            max_guests: 3,
            guest_error: "Enter a valid email address."
          })
        )

      assert %{assigns: assigns} = GuestBooking.assign_seat_cap(socket)
      assert assigns.max_guests == 3
      assert assigns.guest_error == "Enter a valid email address."
    end

    test "clears a stale trim notice once the cap recovers" do
      socket =
        socket_with(
          group_assigns(4, %{
            guest_emails: [],
            max_guests: 0,
            guest_error: "This time only has room for 0 of your guests, so the rest were removed."
          })
        )

      assert %{assigns: assigns} = GuestBooking.assign_seat_cap(socket)
      assert assigns.max_guests == 3
      assert is_nil(assigns.guest_error)
    end
  end

  describe "guests_allowed?/1" do
    test "hidden when the seat cap is zero" do
      refute GuestBooking.guests_allowed?(%{
               max_guests: 0,
               meeting_type: %{allow_guests: true}
             })
    end

    test "still shown for a positive cap" do
      assert GuestBooking.guests_allowed?(%{
               max_guests: 2,
               meeting_type: %{allow_guests: true}
             })
    end

    # A visitor who had typed guests in before a seat broadcast drove the cap
    # to zero must still see the field — now capped at 0/0 — so the trim
    # notice explaining why their guests vanished stays visible. Otherwise
    # the whole field, notice included, disappears silently.
    test "still shown at a zero cap once the field was already open" do
      assert GuestBooking.guests_allowed?(%{
               max_guests: 0,
               meeting_type: %{allow_guests: true},
               guests_open: true
             })
    end
  end

  describe "a type that asks for a number" do
    setup do
      type = %Tymeslot.MeetingTypes.MeetingTypeSchema{
        max_participants: 10,
        allow_guests: true,
        guest_mode: :number
      }

      %{type: type}
    end

    test "a slot with less room lowers the number, with a notice", %{type: type} do
      socket =
        3
        |> group_assigns(%{meeting_type: type, guest_count: 5, guest_emails: []})
        |> socket_with()
        |> GuestBooking.assign_seat_cap()

      assert socket.assigns.guest_count == 2
      assert socket.assigns.guest_error =~ "only has room for 3 people"
    end

    test "forgets guests given the way another type asked", %{type: type} do
      given = %{guest_count: 2, guest_emails: ["a@example.com"]}

      cap = fn type ->
        9
        |> group_assigns(Map.put(given, :meeting_type, type))
        |> socket_with()
        |> GuestBooking.assign_seat_cap()
      end

      assert %{guest_count: 2, guest_emails: []} = cap.(type).assigns

      assert %{guest_count: 0, guest_emails: ["a@example.com"]} =
               cap.(%{type | guest_mode: :email}).assigns
    end

    test "restores the number the form held, cut to the type's limit and the seats left",
         %{type: type} do
      restore = fn type, seats_left, submitted ->
        seats_left
        |> group_assigns(%{meeting_type: type, guest_count: 0, guest_emails: []})
        |> socket_with()
        |> GuestBooking.restore_count(submitted)
        |> Map.fetch!(:assigns)
        |> Map.fetch!(:guest_count)
      end

      assert restore.(type, 9, "3") == 3
      assert restore.(%{type | max_guests_per_booking: 2}, 9, "500") == 2
      assert restore.(type, 3, "9") == 2

      for tampered <- ["-4", "2.5", "3 people", "", nil, %{"0" => "3"}, ["3"]] do
        assert restore.(type, 9, tampered) == 0, "#{inspect(tampered)} was taken"
      end
    end

    test "restores no number where the page does not ask for one", %{type: type} do
      for {why, extra} <- [
            {"a type that asks for addresses", %{meeting_type: %{type | guest_mode: :email}}},
            {"a type without guests", %{meeting_type: %{type | allow_guests: false}}},
            {"a reschedule", %{is_rescheduling: true}}
          ] do
        socket =
          9
          |> group_assigns(Map.merge(%{meeting_type: type, guest_count: 0}, extra))
          |> socket_with()

        assert GuestBooking.restore_count(socket, "3") == socket, why
      end
    end

    test "restores the addresses that pass the checks of adding one", %{type: type} do
      restore = fn type, seats_left, submitted ->
        seats_left
        |> group_assigns(%{
          meeting_type: %{type | guest_mode: :email},
          guest_emails: [],
          form: %{params: %{"email" => "booker@example.com"}}
        })
        |> socket_with()
        |> GuestBooking.restore_emails(submitted)
        |> Map.fetch!(:assigns)
      end

      assert %{guest_emails: ["a@example.com", "b@example.com"], guests_open: true} =
               assigns = restore.(type, 9, ["a@example.com", "b@example.com"])

      assert assigns.guest_error == nil

      assert %{guest_emails: ["a@example.com", "b@example.com"], guest_error: nil} =
               restore.(type, 9, [
                 "a@example.com",
                 "not an address",
                 %{"0" => "map@example.com"},
                 "A@example.com",
                 "booker@example.com",
                 "",
                 "b@example.com"
               ])

      many = for n <- 1..50, do: "guest#{n}@example.com"

      assert restore.(%{type | max_guests_per_booking: 2}, 9, many).guest_emails ==
               Enum.take(many, 2)

      for tampered <- [nil, "a@example.com", %{"0" => "a@example.com"}, [], ["nobody"]] do
        assert restore.(type, 9, tampered).guest_emails == [], "#{inspect(tampered)} was taken"
      end
    end

    test "says so when the seats went while the page was away", %{type: type} do
      for {seats_left, kept} <- [{2, ["a@example.com"]}, {1, []}] do
        assigns =
          seats_left
          |> group_assigns(%{
            meeting_type: %{type | guest_mode: :email},
            guest_emails: [],
            max_guests: seats_left - 1
          })
          |> socket_with()
          |> GuestBooking.restore_emails(["a@example.com", "b@example.com"])
          |> Map.fetch!(:assigns)

        assert assigns.guest_emails == kept
        assert assigns.guest_error =~ "so the rest were removed"
        assert GuestBooking.guests_allowed?(assigns)
      end
    end

    test "restores no addresses where the page does not ask for them", %{type: type} do
      for {why, extra} <- [
            {"a type that asks for a number", %{meeting_type: type}},
            {"a type without guests",
             %{meeting_type: %{type | guest_mode: :email, allow_guests: false}}},
            {"a reschedule", %{meeting_type: %{type | guest_mode: :email}, is_rescheduling: true}}
          ] do
        socket = 9 |> group_assigns(Map.merge(%{guest_emails: []}, extra)) |> socket_with()

        assert GuestBooking.restore_emails(socket, ["a@example.com"]) == socket, why
      end
    end
  end

  describe "summary/1" do
    test "words either kind of guests, and nothing for a booker alone" do
      assert %{text: "a@example.com, b@example.com"} =
               GuestBooking.summary(%{guest_emails: ["a@example.com", "b@example.com"]})

      assert %{text: "4 people"} = GuestBooking.summary(%{guest_emails: [], guest_count: 3})
      assert GuestBooking.summary(%{guest_emails: [], guest_count: 0}) == nil
    end

    test "a series takes no guests, whatever was picked before" do
      assert GuestBooking.summary(%{series: %{id: 1}, guest_count: 3}) == nil
    end
  end

  describe "spots/1" do
    test "the booker's own and their guests by number, not those invited by address" do
      assert GuestBooking.spots(%{guest_emails: [], guest_count: 3}) == 4
      assert GuestBooking.spots(%{guest_emails: ["a@example.com"], guest_count: 0}) == 1
    end

    test "a series holds one spot a session, whatever was picked before" do
      assert GuestBooking.spots(%{series: %{id: 1}, guest_count: 3}) == 1
    end
  end
end
