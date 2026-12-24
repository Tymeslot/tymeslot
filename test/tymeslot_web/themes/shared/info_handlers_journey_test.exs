defmodule TymeslotWeb.Themes.Shared.InfoHandlersJourneyTest do
  @moduledoc """
  The shared flow on a journey of a theme's own, whose moments have their
  own names rather than the classic steps'.

  A calendar refresh with no answer to go by takes nothing off the page,
  whichever moment the visitor is on. A `/book` deep link whose meeting
  type has questions still to answer goes to the moment that asks them. And
  the page names the moment its route opens on before that moment is
  entered. No organiser is resolved here, so a refresh reads nothing and the
  deep link looks no meeting type up.
  """
  use ExUnit.Case, async: true

  @moduletag :scheduling
  @moduletag :unit

  alias Phoenix.Component
  alias Phoenix.LiveView.Socket
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias TymeslotWeb.Themes.Shared.CustomQuestions.Engine, as: QEngine
  alias TymeslotWeb.Themes.Shared.InfoHandlers
  alias TymeslotWeb.Themes.Shared.Journey
  alias TymeslotWeb.Themes.Shared.Journey.Moment
  alias TymeslotWeb.Themes.Shared.Journey.Navigators.Paged
  alias TymeslotWeb.Themes.Shared.LiveHelpers.StepEntry
  alias TymeslotWeb.Themes.Shared.SchedulingInit

  @own_journey %Journey{
    navigator: nil,
    outcomes: %{},
    moments: [
      %Moment{key: :offer, collects: [:meeting_type], component: nil, defaults: []},
      %Moment{key: :when, collects: [:slot], component: nil, defaults: []},
      %Moment{key: :ask, collects: [:answers], component: nil, defaults: []},
      %Moment{key: :you, collects: [:attendee], component: nil, defaults: []}
    ]
  }

  # A journey that asks the questions on the attendee's own moment.
  @asks_beside_attendee %Journey{
    navigator: nil,
    outcomes: %{},
    moments: [
      %Moment{key: :now, collects: [:meeting_type, :slot], component: nil, defaults: []},
      %Moment{key: :you, collects: [:answers, :attendee], component: nil, defaults: []}
    ]
  }

  @question %{
    "id" => "cf-company",
    "type" => "short_text",
    "label" => "Company",
    "required" => true,
    "position" => 0
  }

  describe "a calendar refresh" do
    defp refreshed(current_state) do
      socket = %Socket{
        assigns: %{
          __changed__: %{},
          journey: @own_journey,
          current_state: current_state,
          selected_date: "2027-03-10",
          selected_time: "9:00 AM",
          available_slots: ["9:00 AM"],
          week_slots: nil
        }
      }

      {:noreply, socket} = InfoHandlers.handle_refresh_availability(socket)
      socket.assigns
    end

    test "that reads nothing keeps the day's times and the chosen one" do
      for moment <- [:offer, :when, :you] do
        assert %{available_slots: ["9:00 AM"], selected_time: "9:00 AM"} = refreshed(moment)
      end
    end
  end

  describe "a month that could not be read" do
    defp month_loading(ref) do
      %Socket{
        assigns: %{
          __changed__: %{},
          journey: @own_journey,
          current_state: :when,
          organizer_user_id: nil,
          availability_task_ref: ref,
          availability_status: :loading,
          month_availability_error: nil,
          week_slots: nil,
          auto_select_settled: true
        }
      }
    end

    defp month_failed(reason) do
      ref = make_ref()

      {:noreply, socket} =
        InfoHandlers.handle_availability_error(month_loading(ref), ref, reason)

      socket
    end

    test "blames no calendar when it was the visitor's own limit that stopped it" do
      assert %{availability_status: :error, month_availability_error: message} =
               month_failed(:rate_limited).assigns

      assert message == "No time slots could be loaded. Please try again."
    end

    test "is no longer said to have failed once the month has loaded" do
      failed = month_failed(:calendar_slow)
      assert failed.assigns.month_availability_error == "Calendar is loading slowly"

      ref = make_ref()
      reading = Component.assign(failed, :availability_task_ref, ref)
      {:noreply, loaded} = InfoHandlers.handle_availability_ok(reading, ref, %{})
      assert %{availability_status: :loaded, month_availability_error: nil} = loaded.assigns
    end
  end

  describe "a /book deep link with a question still to answer" do
    # The attendee's moment entered from a link carrying the day and the time,
    # for a meeting type with one required question nobody has answered.
    defp deep_linked(journey) do
      meeting_type = %MeetingTypeSchema{
        id: 1,
        name: "Quick Chat",
        slug: "quick-chat",
        duration_minutes: 30,
        is_active: true,
        custom_fields: [@question]
      }

      socket = %Socket{
        assigns: %{
          __changed__: %{},
          flash: %{},
          journey: journey,
          current_state: :you,
          username_context: nil,
          organizer_user_id: nil,
          reschedule_meeting_uid: nil,
          meeting_type_pinned: false,
          meeting_type: meeting_type,
          selected_date: "2027-03-10",
          selected_time: "9:00 AM",
          engine: QEngine.init([@question])
        }
      }

      StepEntry.handle_booking_entry(socket, %{}).assigns
    end

    test "goes to the moment that asks the questions, whatever it is called" do
      assert deep_linked(@own_journey).current_state == :ask
    end

    test "stays on a moment that asks the questions itself" do
      assert deep_linked(@asks_beside_attendee).current_state == :you
    end
  end

  describe "the page before its first moment is entered" do
    test "names the moment the route opens on" do
      socket = %Socket{
        assigns: %{
          __changed__: %{},
          live_action: :booking,
          journey: %{@own_journey | navigator: Paged}
        }
      }

      assert SchedulingInit.assign_theme_state(socket).assigns.current_state == :you
    end
  end
end
