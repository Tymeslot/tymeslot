defmodule TymeslotWeb.Components.Dashboard.Meetings.CancelSeriesModal do
  @moduledoc """
  Confirms cancelling every session of a series still to come, opened from
  the series modal's "Cancel remaining sessions".

  For a series the host was paid for, and can still refund, it offers the
  single cancel dialog's three refund choices
  (`CancelMeetingModal.refund_choices/1`), the full refund being the
  remaining sessions' share: one session's price for each, never more than
  is left to refund (`Tymeslot.BookingSeries.cancel_remaining/2`), or for a
  package the part of its one price for the dates still to come. For one
  it can no longer refund, it says why up front, as the single cancel
  dialog does (`CancelMeetingModal.no_refund_warning/1`).

  When a confirmation finds that the sessions or the refund have changed
  since the dialog was opened (`changed?`), it says so above the new ones.
  """

  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Components.CoreComponents, only: [info_box: 1]

  alias Phoenix.LiveView.JS
  alias Tymeslot.MeetingPayments
  alias TymeslotWeb.Components.CoreComponents.Modal
  alias TymeslotWeb.Components.Dashboard.Meetings.CancelMeetingModal
  alias TymeslotWeb.Components.Dashboard.Meetings.SeriesCopy

  import TymeslotWeb.Components.PaymentHelpers, only: [format_amount: 2]

  attr :id, :string, required: true
  attr :show, :boolean, required: true

  attr :data, :map,
    default: nil,
    doc:
      "`%{overview: organizer_overview, form: refund form, error: refund errors, changed?: boolean}`"

  attr :target, :any, required: true

  @spec cancel_series_modal(map()) :: Phoenix.LiveView.Rendered.t()
  def cancel_series_modal(assigns) do
    assigns =
      assign(assigns,
        refundable?: assigns.data && MeetingPayments.refundable?(assigns.data.overview.payment),
        series: if(assigns.data, do: assigns.data.overview.series, else: %{})
      )

    ~H"""
    <Modal.confirm_modal
      id={@id}
      show={@show}
      title={SeriesCopy.text(:cancel_remaining, @series)}
      confirm_label={SeriesCopy.text(:confirm, @series)}
      cancel_label={SeriesCopy.text(:keep, @series)}
      confirm_form="cancel-series-form"
      loading_label={dgettext("dashboard_booking_series", "Cancelling...")}
      on_cancel={JS.push("series:hide_cancel", target: @target)}
    >
      <form
        :if={@data}
        id="cancel-series-form"
        phx-submit="series:confirm_cancel"
        phx-target={@target}
        class="space-y-4"
        novalidate
      >
        <div :if={@data.changed?} id="cancel-series-changed" role="alert">
          <.info_box variant={:warning} class="mb-0!">
            {SeriesCopy.text(:changed, @series)}
          </.info_box>
        </div>

        <p>
          {SeriesCopy.text(:question, @series,
            count: @data.overview.upcoming,
            attendee: @series.attendee_name
          )}
        </p>

        <CancelMeetingModal.refund_choices
          :if={@refundable?}
          booking_payment={@data.overview.payment}
          refund_error={@data.error}
          refund_form={@data.form}
          id_prefix="cancel-series"
        >
          <:full>
            <strong>
              {SeriesCopy.text(:refund, @series,
                amount:
                  format_amount(
                    @data.overview.remaining_refund_cents,
                    @data.overview.payment.currency
                  )
              )}
            </strong>
            {SeriesCopy.text(:share, @series)}
          </:full>
        </CancelMeetingModal.refund_choices>
        <CancelMeetingModal.no_refund_warning booking_payment={@data.overview.payment} />

        <p class="text-tymeslot-500">
          {SeriesCopy.text(:consequences, @series)}
        </p>
      </form>
    </Modal.confirm_modal>
    """
  end
end
