defmodule TymeslotWeb.Themes.Shared.Components.GuestField do
  @moduledoc """
  Shared guest field for scheduling themes, as the meeting type asks for
  guests (`Tymeslot.Bookings.BookerGuests.asks_for/1`).

  By email, it is a collapsible chip/token input the invitee adds addresses
  to. By number, it is a picker of how many people are coming, the booker
  included, always open. All state lives in the parent LiveView
  (`guest_emails`, `guest_count`, `guest_input`, `guest_error`,
  `guests_open`); this component is purely presentational and forwards its
  events to the booking-step component via `phx-target`, which relays them to
  the LiveView.

  The markup is theme-agnostic and ships no styling of its own. The shared
  structure of the `guest-*` classes lives in
  `assets/css/scheduling/shared/components/booking-fields.css`; each theme
  sets its look through the tokens that file reads, and keeps any rule it
  treats differently in its own `booking-form.css`.

  The add input lives in its own `<form>` (a sibling of the main booking form,
  never nested) so pressing Enter adds a guest instead of submitting the
  booking.
  """

  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  use TymeslotWeb.Components.CoreComponents, only: [icon: 1]

  alias Tymeslot.Bookings.BookerGuests

  attr :meeting_type, :any, required: true, doc: "decides how the field asks for guests"
  attr :guest_emails, :list, required: true
  attr :guest_count, :integer, required: true, doc: "guests coming with the booker, by number"
  attr :guest_input, :string, default: ""
  attr :guest_error, :string, default: nil
  attr :guests_open, :boolean, default: false
  attr :max_guests, :integer, required: true

  attr :show_cap, :boolean,
    default: true,
    doc: "Whether the header shows `added/cap`; see `GuestBooking.cap_visible?/1`"

  attr :target, :any, required: true

  @spec guest_field(map()) :: Phoenix.LiveView.Rendered.t()
  def guest_field(assigns) do
    case BookerGuests.asks_for(assigns.meeting_type) do
      :number -> people_picker(assigns)
      _by_email -> address_field(assigns)
    end
  end

  # Neither button is ever `disabled`: the one just pressed would lose the
  # keyboard focus at the end of its range. At a cap the page may not show,
  # the "more" button stays plain and the refusal says why.
  defp people_picker(assigns) do
    ~H"""
    <div class="guest-field" data-testid="guest-field">
      <div class="guest-count" role="group" aria-labelledby="guest-count-label">
        <div class="guest-count__text">
          <span id="guest-count-label" class="guest-field__label">
            {dgettext("booking", "How many people are coming?")}
          </span>
          <span class="guest-field__count" data-testid="guest-count-hint">{count_hint(assigns)}</span>
        </div>
        <div class="guest-count__stepper">
          <button
            type="button"
            class="guest-add__button guest-count__step"
            phx-click="change_guest_count"
            phx-value-change="-1"
            phx-target={@target}
            aria-label={dgettext("booking", "One person fewer")}
            aria-disabled={to_string(@guest_count == 0)}
            data-testid="guest-count-fewer"
          >
            <.icon name="hero-minus" class="w-4 h-4 stroke-2" />
          </button>
          <%!-- Posts with the booking form, so a page that reconnects gets the number back (`GuestBooking.restore_count/2`). --%>
          <input type="hidden" name="guest_count" value={@guest_count} form="booking-form" />
          <output
            class="guest-field__label guest-count__value"
            aria-live="polite"
            data-testid="guest-count-people"
          >
            {@guest_count + 1}
          </output>
          <button
            type="button"
            class="guest-add__button guest-count__step"
            phx-click="change_guest_count"
            phx-value-change="1"
            phx-target={@target}
            aria-label={dgettext("booking", "One person more")}
            aria-disabled={to_string(@show_cap and @guest_count >= @max_guests)}
            data-testid="guest-count-more"
          >
            <.icon name="hero-plus" class="w-4 h-4 stroke-2" />
          </button>
        </div>
      </div>
      <p :if={@guest_error} class="guest-field__error" role="alert">{@guest_error}</p>
    </div>
    """
  end

  defp count_hint(%{show_cap: true} = assigns) do
    dngettext(
      "booking",
      "Including you, up to %{count} person",
      "Including you, up to %{count} people",
      assigns.max_guests + 1
    )
  end

  defp count_hint(_assigns), do: dgettext("booking", "Including you")

  defp address_field(assigns) do
    ~H"""
    <div class="guest-field" data-testid="guest-field">
      <%= if @guests_open or @guest_emails != [] do %>
        <div class="guest-field__header">
          <span class="guest-field__label">{dgettext("booking", "Guests")}</span>
          <div class="guest-field__header-meta">
            <span class="guest-field__count" data-testid="guest-count">{guest_count(assigns)}</span>
            <button
              type="button"
              class="guest-field__close"
              phx-click="close_guests"
              phx-target={@target}
              aria-label={dgettext("booking", "Close")}
              data-testid="guest-close"
            >
              <.icon name="hero-x-mark" class="w-3.5 h-3.5 stroke-2" />
            </button>
          </div>
        </div>

        <%!-- Post with the booking form, so a page that reconnects gets the guests back (`GuestBooking.restore_emails/2`). --%>
        <input
          :for={email <- @guest_emails}
          type="hidden"
          name="guest_emails[]"
          value={email}
          form="booking-form"
        />
        <ul :if={@guest_emails != []} class="guest-chips">
          <li :for={email <- @guest_emails} class="guest-chip" data-testid="guest-chip">
            <span class="guest-chip__avatar" aria-hidden="true">{guest_initial(email)}</span>
            <span class="guest-chip__email">{email}</span>
            <button
              type="button"
              class="guest-chip__remove"
              phx-click="remove_guest"
              phx-value-email={email}
              phx-target={@target}
              aria-label={dgettext("booking", "Remove guest %{email}", email: email)}
            >
              <.icon name="hero-x-mark" class="w-3.5 h-3.5 stroke-2" />
            </button>
          </li>
        </ul>

        <form
          :if={not @show_cap or length(@guest_emails) < @max_guests}
          id="guest-add-form"
          class="guest-add"
          phx-submit="add_guest"
          phx-change="guest_input_change"
          phx-target={@target}
          novalidate
        >
          <%!-- raw-input: sits in the .guest-add flex row beside the Add button and every theme styles it by .guest-add__input, which <.input> would move to the wrapper --%>
          <input
            type="email"
            name="guest_email"
            class="guest-add__input"
            value={@guest_input}
            placeholder={dgettext("booking", "guest@example.com")}
            autocomplete="off"
            phx-debounce="blur"
            aria-label={dgettext("booking", "Guest email address")}
            data-testid="guest-input"
          />
          <button type="submit" class="guest-add__button" data-testid="guest-add">
            {dgettext("booking", "Add")}
          </button>
        </form>

        <p :if={@guest_error} class="guest-field__error" role="alert">{@guest_error}</p>
      <% else %>
        <button
          type="button"
          class="guest-field__toggle"
          phx-click="toggle_guests"
          phx-target={@target}
          data-testid="guest-toggle"
        >
          {dgettext("booking", "+ Add guests")}
        </button>
      <% end %>
    </div>
    """
  end

  defp guest_count(%{show_cap: true} = assigns),
    do: "#{length(assigns.guest_emails)}/#{assigns.max_guests}"

  defp guest_count(assigns), do: Integer.to_string(length(assigns.guest_emails))

  defp guest_initial(email) do
    case email |> to_string() |> String.trim() |> String.first() do
      nil -> "?"
      letter -> String.upcase(letter)
    end
  end
end
