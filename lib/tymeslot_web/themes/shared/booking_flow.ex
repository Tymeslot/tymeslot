defmodule TymeslotWeb.Themes.Shared.BookingFlow do
  @moduledoc """
  Shared booking orchestration for all scheduling themes.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Phoenix.Component
  alias Phoenix.LiveView
  alias Tymeslot.Security.InputProcessor
  alias TymeslotWeb.Live.Scheduling.BookingConfig
  alias TymeslotWeb.Live.Scheduling.Handlers.BookingErrorMessage
  alias TymeslotWeb.Live.Scheduling.Handlers.BookingSubmissionHandlerComponent
  alias TymeslotWeb.Live.Scheduling.Telemetry
  alias TymeslotWeb.Themes.Shared.BookingLocation
  alias TymeslotWeb.Themes.Shared.BookingSuccess
  alias TymeslotWeb.Themes.Shared.Journey
  alias TymeslotWeb.Themes.Shared.Journey.Facts.Series
  alias TymeslotWeb.Themes.Shared.Journey.Navigators.Reveal
  alias TymeslotWeb.Themes.Shared.Journey.Progress
  alias TymeslotWeb.Themes.Shared.Journey.Runtime
  alias TymeslotWeb.Themes.Shared.PackageBooking

  @type transition_fun :: (Phoenix.LiveView.Socket.t(), atom(), map() ->
                             Phoenix.LiveView.Socket.t())

  @doc """
  Handles booking submission from the LiveView.
  This centralizes the validation and submission logic by delegating to
  the shared BookingSubmissionHandlerComponent.

  When the meeting type requires payment, the handler returns a socket that
  is already configured to redirect to the Stripe Checkout URL — we forward
  that socket without transitioning to the confirmation step so the
  attendee leaves the booking flow for the hosted payment page.

  When the booker is embedded inside an iframe (Stripe Checkout cannot
  render in an iframe), the handler instead instructs the browser to open
  Checkout in a new tab and we transition to the local `:awaiting_payment`
  view; the LiveView subscribes to `meeting_payment:<id>` and flips back
  to `:confirmation` on `:paid`, or on `:expired` to the moment collecting
  the attendee (`Progress.moment_for(journey, :attendee)`, the classic
  booking step).
  """
  @spec submit_booking(Phoenix.LiveView.Socket.t(), map(), transition_fun()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def submit_booking(socket, booking_params, transition_fun) do
    # A series checked again after the booker changed it is booked once
    # that check answers: the submit waits, disabled, until then.
    if socket.assigns[:submitting] or Series.rechecking?(socket.assigns) do
      {:noreply, socket}
    else
      case BookingLocation.validate(socket) do
        {:ok, socket} ->
          dispatch_booking(socket, booking_params, transition_fun)

        # The chosen location asks the booker for something they have not
        # given yet (a phone number to call them on). Surfaced inline on the
        # picker rather than as a flash, and never dispatched, so no meeting
        # is created half-addressed.
        {:error, socket} ->
          {:noreply, socket |> assign(:submitting, false) |> focus_first_error()}
      end
    end
  end

  defp dispatch_booking(socket, booking_params, transition_fun) do
    socket = assign(socket, :submitting, true)

    case BookingSubmissionHandlerComponent.submit_booking(socket, booking_params) do
      # The meeting type's redirect goes on the socket last: LiveView raises
      # on a second navigation in the same callback.
      {:ok, socket} ->
        {:noreply, socket |> transition_fun.(:confirmation, %{}) |> BookingSuccess.dispatch()}

      # Payment is due, at Stripe or in a tab of its own: the booker has given
      # their details, whether or not they go on to pay.
      {:redirect, socket} ->
        {:noreply, Telemetry.steps_completed(socket, [:attendee])}

      {:awaiting_payment, socket} ->
        socket = Telemetry.steps_completed(socket, [:attendee])
        {:noreply, transition_fun.(socket, :awaiting_payment, %{})}

      {:slot_taken, socket} ->
        {:noreply, return_to_schedule_for_new_slot(socket, transition_fun)}

      # The sessions lost are already named on the series moment.
      {:series_unavailable, socket} ->
        {:noreply, return_to_series(socket, transition_fun)}

      # The package on the page is not the one that can be booked: its dates,
      # read again, say what changed.
      {:package_refused, socket} ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> show_package_dates(transition_fun)
         |> PackageBooking.focus_dates()}

      # The host changed how the type is booked, and the page holds it as it
      # now is: the booker chooses again from what there is.
      {:offer_changed, socket} ->
        {:noreply, socket |> assign(:submitting, false) |> show_offer(transition_fun)}

      # A bot must not be able to tell the honeypot from a real booking, so
      # it lands on the same confirmation step, with no flash, as a real one.
      {:honeypot, socket} ->
        {:noreply, transition_fun.(socket, :confirmation, %{})}

      {:error, socket} ->
        {:noreply, socket |> assign(:submitting, false) |> focus_first_error()}
    end
  end

  # A refused submit moves the focus to the first field it refused, which may
  # be out of view above the button (`assets/js/focus_first_error.js`). A
  # refusal that names no field leaves the focus where it is.
  defp focus_first_error(socket), do: LiveView.push_event(socket, "focus-first-error", %{})

  @doc """
  Recovers from a lost slot race: drops the stale time, returns to the moment
  collecting the slot (the classic schedule step), which refreshes month
  availability, and reloads that day's slots so the just-taken time
  disappears and the booker can immediately pick another. The error flash is
  expected to already be set by the caller (the submission handler, or a live
  seat update that found the chosen time full).
  """
  @spec return_to_schedule_for_new_slot(Phoenix.LiveView.Socket.t(), transition_fun()) ::
          Phoenix.LiveView.Socket.t()
  def return_to_schedule_for_new_slot(socket, transition_fun) do
    socket =
      socket
      |> assign(:submitting, false)
      |> assign(:selected_time, nil)
      |> assign(:available_slots, [])
      |> then(&transition_fun.(&1, Progress.moment_for(&1.assigns.journey, :slot), %{}))

    case socket.assigns[:selected_date] do
      nil ->
        socket

      date ->
        send(self(), {:load_slots, date})
        assign(socket, :loading_slots, true)
    end
  end

  @doc """
  Reads a package's dates again after a seat on one was taken or given back,
  or the host moved one, and shows them as they stand.

  A visitor who has moved past the dates goes back to them when they are not
  what they saw: other dates or lengths, or a package that can no longer be
  booked. On a page that shows the dates and the details together, a package
  that can be booked again opens its details here. An outcome (a booking made, a payment
  waited for) is left alone.
  """
  @spec refresh_package(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_package(socket) do
    before = socket.assigns

    if Journey.moment(before.journey, before[:current_state]) do
      refreshed = PackageBooking.load(socket)

      shown =
        case package_change(before, refreshed.assigns) do
          nil -> refreshed
          reason -> refreshed |> flash_package_change(reason) |> show_changed_package(before)
        end

      shown |> Runtime.settle() |> Runtime.enter_ready()
    else
      socket
    end
  end

  @doc """
  Tells a visitor whose page is mounted again from its URL (a reconnect, a
  language switch) what changed about the package it showed
  (`PackageBooking.carried_change/2`), as `refresh_package/1` tells one whose
  page stayed connected, and takes them back to what there is to choose. A
  type that is no package any more forgets the day and time the URL carried:
  they were the package's first date, never the booker's pick.
  """
  @spec resume_package(LiveView.Socket.t(), map()) :: LiveView.Socket.t()
  def resume_package(socket, params) do
    case PackageBooking.carried_change(socket.assigns, params) do
      nil ->
        socket

      :package_ended ->
        socket |> flash_package_change(:package_ended) |> choose_slot_again()

      reason ->
        socket |> flash_package_change(reason) |> resume_on_dates()
    end
  end

  # A page that shows its dates and its form together keeps the focus where it
  # is: moving it leaves a field while the browser is still sending back what
  # was typed there, and the half-empty form that sends would replace it.
  defp resume_on_dates(socket) do
    if Reveal.journey?(socket.assigns.journey),
      do: Runtime.settle(socket),
      else: show_changed_package(socket, socket.assigns)
  end

  defp choose_slot_again(socket) do
    cleared = Component.assign(socket, selected_date: nil, selected_time: nil, carried_time: nil)

    if Progress.at_or_before?(socket.assigns, :slot) and
         not Progress.collecting_now?(socket.assigns, :slot),
       do: cleared,
       else:
         Runtime.transition_to(cleared, Progress.moment_for(cleared.assigns.journey, :slot), %{})
  end

  defp package_change(before, now) do
    cond do
      PackageBooking.spans(before) != PackageBooking.spans(now) -> :package_changed
      PackageBooking.open?(before) and not PackageBooking.open?(now) -> :package_unavailable
      true -> nil
    end
  end

  # Before the dates are on screen nothing has changed for the visitor.
  defp flash_package_change(socket, reason) do
    if Progress.collecting_now?(socket.assigns, :slot) or
         not Progress.at_or_before?(socket.assigns, :slot),
       do: LiveView.put_flash(socket, :error, BookingErrorMessage.message(reason)),
       else: socket
  end

  defp show_changed_package(socket, before) do
    if Progress.at_or_before?(before, :slot) do
      Runtime.settle(socket)
    else
      socket |> show_package_dates(&Runtime.transition_to/3) |> PackageBooking.focus_dates()
    end
  end

  defp show_offer(socket, transition_fun) do
    if PackageBooking.package?(socket.assigns),
      do: socket |> show_package_dates(transition_fun) |> PackageBooking.focus_dates(),
      else: transition_fun.(socket, Progress.moment_for(socket.assigns.journey, :slot), %{})
  end

  # A page that shows its moments together already has the dates on it, and
  # settling closes what a closed package rules out; a paged one goes back.
  defp show_package_dates(socket, transition_fun) do
    journey = socket.assigns.journey

    if Reveal.journey?(journey) or Progress.collecting_now?(socket.assigns, :slot),
      do: socket |> PackageBooking.load() |> Runtime.settle(),
      else: transition_fun.(socket, Progress.moment_for(journey, :slot), %{})
  end

  # Back to the moment collecting the series, or to the slot's on a journey
  # without one (a single session cannot lose a series' sessions, so that is
  # only a guard).
  defp return_to_series(socket, transition_fun) do
    journey = socket.assigns.journey
    moment = Progress.moment_for(journey, :series) || Progress.moment_for(journey, :slot)

    socket
    |> assign(:submitting, false)
    |> transition_fun.(moment, %{})
  end

  @spec handle_form_validation(Phoenix.LiveView.Socket.t(), map()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_form_validation(socket, booking_params) do
    # Show validation errors only after the user has interacted with the form.
    # `touched_fields` is populated by the field_blur event handler; `_target`
    # is a fallback for phx-change events that include it in the params.
    touched_fields = socket.assigns[:touched_fields] || MapSet.new()

    form_touched =
      socket.assigns[:form_touched] ||
        MapSet.size(touched_fields) > 0 ||
        Map.has_key?(booking_params, "_target")

    # Filter errors to only show for fields the user has actually interacted
    # with (blurred). This matches the per-field validation UX of auth and
    # contact forms — touching name doesn't reveal email errors.
    visible_errors =
      case InputProcessor.validate_form(booking_params, BookingConfig.booking_field_spec()) do
        {:ok, _sanitized_params} -> %{}
        {:error, errors} -> filter_errors_for_touched_fields(errors, touched_fields)
      end

    socket =
      socket
      |> assign(:form, Component.to_form(booking_params))
      |> assign(:validation_errors, visible_errors)
      |> assign(:form_touched, form_touched)

    {:noreply, socket}
  end

  defp filter_errors_for_touched_fields(errors, touched_fields) do
    Map.filter(errors, fn {field, _msg} ->
      MapSet.member?(touched_fields, Atom.to_string(field))
    end)
  end
end
