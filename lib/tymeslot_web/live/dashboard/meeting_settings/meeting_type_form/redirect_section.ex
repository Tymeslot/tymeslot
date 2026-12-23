defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.RedirectSection do
  @moduledoc """
  Stateless function component for the meeting-type form's redirect
  section: where a booker is sent once a new booking is made, and whether
  the booking's details go with them.

  The address input dispatches `update_redirect_url` and the switch
  `toggle_redirect_pass_details`, both to the parent `MeetingTypeForm`
  (`@myself`), which hands them to `RedirectHandlers`. An address that
  is not a full web address shows its error beside the input and is not
  saved (`Tymeslot.MeetingTypes.RedirectUrl`); the stored one stays in
  force meanwhile.

  The switch stays available without an address: in an embed it also
  decides whether the embedding page's `onSuccess` callback is told who
  booked (`Tymeslot.Bookings.RedirectParams`).

  The redirect can be a gated feature (`booking_redirect_allowed`). Without
  access a type with no redirect shows the placeholder registered under
  `:feature_placeholder_components[:booking_redirect]`; a type that already
  has one keeps it, read-only and marked as paused, with a button to remove
  it, and its bookers see the confirmation until the host has access
  (`Tymeslot.MeetingTypes.RedirectAccess`).

  A type that asks bookers to confirm their email never redirects, since
  they have to be told to check their inbox; the section says so.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  import TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.SeriesSection, only: [note: 1]

  alias Tymeslot.MeetingTypes.RedirectUrl
  alias TymeslotWeb.Helpers.ContextErrors
  alias TymeslotWeb.Helpers.FeaturePlaceholders

  attr :redirect_url, :string, default: nil
  attr :redirect_pass_details, :boolean, required: true
  attr :allowed, :boolean, required: true
  attr :requires_email_verification, :boolean, default: false
  attr :errors, :list, default: []
  attr :form_id, :string, required: true
  attr :current_user, :any, default: nil
  attr :myself, :any, required: true

  @spec redirect_section(map()) :: Phoenix.LiveView.Rendered.t()
  def redirect_section(
        %{allowed: false, redirect_url: url, redirect_pass_details: false} = assigns
      )
      when url in [nil, ""] do
    assigns =
      assign(assigns, :placeholder_component, FeaturePlaceholders.component(:booking_redirect))

    ~H"""
    <section data-testid="redirect-locked">
      <%= if @placeholder_component do %>
        <.live_component
          module={@placeholder_component}
          id={"booking-redirect-upgrade-#{@form_id}"}
          feature={:booking_redirect}
          current_user={@current_user}
        />
      <% else %>
        <%!-- No placeholder registered: a minimal notice rather than nothing,
              so a misconfiguration is noticed. --%>
        <.card class="text-center">
          <p class="text-token-sm text-tymeslot-500">
            {ContextErrors.booking_redirect_not_allowed_message()}
          </p>
        </.card>
      <% end %>
    </section>
    """
  end

  def redirect_section(assigns) do
    assigns = assign(assigns, :max_length, RedirectUrl.max_length())

    ~H"""
    <section class="space-y-4" data-testid="redirect-section">
      <.subsection_header
        icon="hero-arrow-top-right-on-square"
        title={dgettext("dashboard_meeting_form", "Redirect after booking")}
      />

      <.note :if={not @allowed} variant={:warning} testid="redirect-paused">
        {dgettext(
          "dashboard_meeting_form",
          "The redirect is paused: invitees see the confirmation until you upgrade."
        )}
      </.note>

      <.note
        :if={@allowed and @requires_email_verification}
        variant={:info}
        testid="redirect-email-verification"
      >
        {dgettext(
          "dashboard_meeting_form",
          "This meeting type asks invitees to confirm their email, so they are told to check their inbox and are not redirected."
        )}
      </.note>

      <div class="space-y-2">
        <label class="label" for="redirect-url">
          {dgettext("dashboard_meeting_form", "Redirect URL")}
        </label>

        <.input
          type="url"
          id="redirect-url"
          name="meeting_type[redirect_url]"
          value={@redirect_url}
          maxlength={@max_length}
          placeholder="https://example.com/thank-you"
          autocomplete="off"
          disabled={not @allowed}
          aria-describedby="redirect-url-help"
          phx-change="update_redirect_url"
          phx-debounce="500"
          phx-target={@myself}
          data-testid="redirect-url"
        />

        <p :for={error <- @errors} class="text-token-sm text-red-600">{error}</p>

        <p id="redirect-url-help" class="text-token-sm text-tymeslot-500">
          {dgettext(
            "dashboard_meeting_form",
            "Send invitees to this page after they book instead of showing the confirmation. Leave blank to show the confirmation."
          )}
        </p>
      </div>

      <.setting_row
        id="redirect-pass-details-toggle"
        label={dgettext("dashboard_meeting_form", "Pass event details to your redirected page")}
        description={
          dgettext(
            "dashboard_meeting_form",
            "Include booking info like invitee name, email, and event time in the redirect URL"
          )
        }
        checked={@redirect_pass_details}
        disabled={not @allowed}
        on_change="toggle_redirect_pass_details"
        target={@myself}
        data-testid="redirect-pass-details-toggle"
      />

      <.action_button
        :if={not @allowed}
        type="button"
        variant={:secondary}
        phx-click="remove_redirect"
        phx-target={@myself}
        data-testid="redirect-remove"
      >
        {dgettext("dashboard_meeting_form", "Remove redirect")}
      </.action_button>
    </section>
    """
  end
end
