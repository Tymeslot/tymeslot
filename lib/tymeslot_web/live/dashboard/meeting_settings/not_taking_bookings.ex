defmodule TymeslotWeb.Dashboard.MeetingSettings.NotTakingBookings do
  @moduledoc """
  What the meeting settings page says when the host's account keeps guests
  from booking a meeting type: a group type is paused without group bookings
  on the plan (`Tymeslot.MeetingTypes.GroupAccess`), and a paid one is not
  offered while the host cannot take payments
  (`Tymeslot.MeetingTypes.PaymentAccess`). The booking page leaves both out,
  so the host is told here rather than by a guest.
  """
  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.PaymentAccess
  alias TymeslotWeb.Components.CoreComponents.Feedback
  alias TymeslotWeb.Helpers.PaymentsAccessMessage

  attr :type, :map, required: true
  attr :group_bookings_allowed, :boolean, required: true
  attr :payments_access, :any, required: true, doc: "`PaymentAccess.host_access/2`"

  @doc "The pills naming the reasons, beside the type's name."
  @spec pills(map()) :: Phoenix.LiveView.Rendered.t()
  def pills(assigns) do
    ~H"""
    <Feedback.pill
      :if={paused?(@type, @group_bookings_allowed)}
      tone={:warning}
      icon="hero-pause-circle-mini"
      data-testid="group-type-paused"
    >
      {dgettext("dashboard_meeting_types", "Paused")}
    </Feedback.pill>
    <Feedback.pill
      :if={PaymentAccess.refusal(@type, @payments_access)}
      tone={:warning}
      icon="hero-exclamation-triangle-mini"
      data-testid="paid-type-unsellable"
    >
      {dgettext("dashboard_meeting_types", "Not offered")}
    </Feedback.pill>
    """
  end

  attr :type, :map, required: true
  attr :group_bookings_allowed, :boolean, required: true
  attr :payments_access, :any, required: true, doc: "`PaymentAccess.host_access/2`"

  @doc "The reasons in full, with what opens the type for booking again."
  @spec notices(map()) :: Phoenix.LiveView.Rendered.t()
  def notices(assigns) do
    assigns =
      assign(assigns, :refusal, PaymentAccess.refusal(assigns.type, assigns.payments_access))

    ~H"""
    <p
      :if={paused?(@type, @group_bookings_allowed)}
      class="mt-1 text-token-xs text-amber-700 leading-relaxed"
      data-testid="group-type-paused-notice"
    >
      {paused_reason()}
    </p>
    <p
      :if={@refusal}
      class="mt-1 text-token-xs text-amber-700 leading-relaxed"
      data-testid="paid-type-unsellable-notice"
    >
      {unsellable_reason(@refusal)}
    </p>
    """
  end

  defp paused_reason do
    dgettext(
      "dashboard_meeting_types",
      "Group bookings are not included in your current plan, so this meeting type is taking no new bookings. Existing bookings are unaffected. Upgrade, or set the participant limit to 1, to take bookings again."
    )
  end

  # Without payments on the plan the form shows no price to remove, so
  # upgrading is the only advice.
  defp unsellable_reason(:insufficient_plan) do
    dgettext(
      "dashboard_meeting_types",
      "Meeting payments are not included in your current plan, so this meeting type is taking no new bookings. Existing bookings are unaffected. Upgrade to take bookings again."
    )
  end

  # Payments switched off for everyone, or an access check that could not be
  # made, has its own words; what is left is an account that cannot charge.
  defp unsellable_reason(refusal) do
    PaymentsAccessMessage.for_reason(refusal) ||
      dgettext(
        "dashboard_meeting_types",
        "Not offered to guests until payments are reconnected. Existing bookings are unaffected."
      )
  end

  defp paused?(type, group_bookings_allowed),
    do: not group_bookings_allowed and MeetingTypes.group_type?(type)
end
