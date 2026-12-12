defmodule TymeslotWeb.Components.Dashboard.Meetings.AddGuestsModal do
  @moduledoc """
  Lets the host invite colleagues to a booking that already exists.

  Deliberately not gated on the meeting type's `allow_guests`: that setting
  decides whether the person booking may bring anyone, and says nothing about
  whom the host may invite to their own meeting afterwards.

  Addresses are collected one at a time, the way they are collected everywhere
  else in the app, so what is about to be sent is visible as a list rather than
  as text that still has to be parsed. Nothing is sent until the host says so.

  The guests already on the booking are listed rather than merely counted, so
  the host can see who has answered before adding to the list.
  """

  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  alias TymeslotWeb.Components.CoreComponents.Buttons
  alias TymeslotWeb.Components.CoreComponents.Forms
  alias TymeslotWeb.Components.CoreComponents.Icons
  alias TymeslotWeb.Components.CoreComponents.Modal
  alias TymeslotWeb.Components.Dashboard.ContactSuggestions
  alias TymeslotWeb.Components.Dashboard.Meetings.GuestStatusPill

  attr :id, :string, required: true
  attr :show, :boolean, required: true
  attr :meeting, :map, default: nil
  attr :staged, :list, default: []
  attr :error, :string, default: nil
  attr :input, :string, default: "", doc: "the refused entry, kept for correcting"
  attr :existing, :list, default: []
  attr :remaining, :integer, default: 0
  attr :on_cancel, Phoenix.LiveView.JS, required: true
  attr :confirm_event, :string, required: true
  attr :target, :any, required: true

  @spec add_guests_modal(map()) :: Phoenix.LiveView.Rendered.t()
  def add_guests_modal(assigns) do
    ~H"""
    <Modal.modal id={@id} show={@show} on_cancel={@on_cancel} size={:medium}>
      <:header>
        <div class="flex items-center gap-2">
          <Icons.icon name="hero-user-plus" class="w-5 h-5 text-green-600" />
          {dgettext("dashboard_bookings", "Add guest")}
        </div>
      </:header>

      <div :if={@meeting} class="space-y-5">
        <p class="text-tymeslot-600 font-medium text-lg leading-relaxed">
          {dgettext(
            "dashboard_bookings",
            "Everyone you add receives the invitation with the calendar file, and can accept or decline. The guests already invited hear nothing."
          )}
        </p>

        <div>
          <p class="text-token-sm font-black uppercase tracking-wide text-tymeslot-400 mb-2">
            {dgettext("dashboard_bookings", "Email addresses")}
          </p>

          <div :if={@staged != []} class="flex flex-wrap gap-2 mb-3">
            <span
              :for={guest <- @staged}
              class="inline-flex items-center gap-1.5 pl-3 pr-1.5 py-1 rounded-token-full bg-turquoise-50 border border-turquoise-200 text-turquoise-800 font-medium"
            >
              {guest.name || guest.email}
              <span :if={guest.name} class="font-normal text-turquoise-700">{guest.email}</span>
              <button
                type="button"
                phx-click="unstage_guest"
                phx-value-email={guest.email}
                phx-target={@target}
                class="w-5 h-5 rounded-token-full hover:bg-turquoise-200 flex items-center justify-center transition-colors"
                aria-label={dgettext("dashboard_bookings", "Remove %{email}", email: guest.email)}
              >
                <Icons.icon name="hero-x-mark" class="w-3 h-3" />
              </button>
            </span>
          </div>

          <form
            :if={length(@staged) < @remaining}
            id="stage-guest-form"
            phx-submit="stage_guest"
            phx-target={@target}
            class="flex gap-3"
            novalidate
          >
            <Forms.input
              type="text"
              inputmode="email"
              id="stage-guest-email"
              name="email"
              value={@input}
              placeholder="colleague@example.com"
              autocomplete="off"
              class="flex-1"
            />
            <Buttons.action_button type="submit" variant={:secondary}>
              {dgettext("dashboard_bookings", "Add")}
            </Buttons.action_button>
          </form>
          <%!-- Outside the form, which disappears once the list is full, so a
                refusal explaining that is still seen. --%>
          <p :if={@error} class="form-error" role="alert">{@error}</p>
          <ContactSuggestions.contact_suggestions for="stage-guest-email" submit named />

          <p class="text-tymeslot-500 font-medium mt-2">
            {dngettext(
              "dashboard_bookings",
              "Room for one more guest.",
              "Room for %{count} more guests.",
              @remaining - length(@staged)
            )}
          </p>
        </div>

        <div :if={@existing != []} class="space-y-2">
          <p class="text-token-sm font-black uppercase tracking-wide text-tymeslot-400">
            {dgettext("dashboard_bookings", "Already invited")}
          </p>
          <ul class="space-y-1">
            <li
              :for={guest <- @existing}
              class="flex items-center justify-between gap-3 text-tymeslot-600 font-medium"
            >
              <span class="truncate">
                {guest.name || guest.email}
                <span :if={guest.name} class="font-normal text-tymeslot-400">{guest.email}</span>
              </span>
              <GuestStatusPill.guest_status_pill status={guest.status} />
            </li>
          </ul>
        </div>
      </div>

      <:footer>
        <div class="flex justify-end gap-3">
          <Buttons.action_button variant={:secondary} phx-click={@on_cancel}>
            {dgettext("dashboard_common", "Cancel")}
          </Buttons.action_button>
          <Buttons.action_button
            variant={:primary}
            disabled={@staged == []}
            phx-click={@confirm_event}
            phx-target={@target}
          >
            {dgettext("dashboard_bookings", "Send invitation")}
          </Buttons.action_button>
        </div>
      </:footer>
    </Modal.modal>
    """
  end
end
