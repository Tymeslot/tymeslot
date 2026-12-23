defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.PackageChoice do
  @moduledoc """
  The fixed-dates section's question for a group type: whether people book
  each date on its own, or all of them together as one package, and the line
  saying where a package stands (`PackageHandlers.status/2`).

  Both cards dispatch `choose_dates_booked` with a `choice`, which the parent
  `MeetingTypeForm` hands to `PackageHandlers.choose/2`.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.MeetingTypes.SeriesSettings
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.OptionCard

  attr :package, :boolean, required: true, doc: "whether the form holds the type as a package"
  attr :dates_lock, :atom, required: true, doc: "`PackageDates.lock/2`'s answer"

  attr :conflict, :string,
    default: nil,
    doc: "`SeriesHandlers.package_conflict/1`: why the type's settings rule a package out"

  attr :errors, :list, default: [], doc: "why the choice could not be saved, worded"
  attr :form_id, :string, required: true
  attr :myself, :any, required: true

  @spec package_choice(map()) :: Phoenix.LiveView.Rendered.t()
  def package_choice(assigns) do
    ~H"""
    <div
      role="group"
      aria-labelledby={"dates-booked-title-#{@form_id}"}
      aria-describedby={@dates_lock && "dates-booked-reason-#{@form_id}"}
      class="space-y-3"
      data-testid="dates-booked"
    >
      <p
        id={"dates-booked-title-#{@form_id}"}
        class="text-token-sm font-semibold text-tymeslot-800"
      >
        {dgettext("dashboard_meeting_fixed_dates", "How do people book these dates?")}
      </p>
      <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
        <OptionCard.option_card
          id={"dates-booked-each-#{@form_id}"}
          testid="dates-booked-each"
          selected={not @package}
          disabled={@dates_lock != nil}
          icon="hero-calendar"
          title={dgettext("dashboard_meeting_fixed_dates", "Each date on its own")}
          description={
            dgettext(
              "dashboard_meeting_fixed_dates",
              "People pick the date that suits them. A price is for one date."
            )
          }
          phx-click="choose_dates_booked"
          phx-value-choice="each"
          phx-target={@myself}
        />
        <OptionCard.option_card
          id={"dates-booked-package-#{@form_id}"}
          testid="dates-booked-package"
          selected={@package}
          disabled={@dates_lock != nil or (not @package and @conflict != nil)}
          reason={if is_nil(@dates_lock) and not @package, do: @conflict}
          icon="hero-rectangle-stack"
          title={dgettext("dashboard_meeting_fixed_dates", "All dates together, as one package")}
          description={
            dgettext(
              "dashboard_meeting_fixed_dates",
              "People book every date at once. A price is for the whole package."
            )
          }
          phx-click="choose_dates_booked"
          phx-value-choice="package"
          phx-target={@myself}
        />
      </div>
      <p
        :if={@dates_lock}
        id={"dates-booked-reason-#{@form_id}"}
        class="text-token-sm font-medium text-tymeslot-700"
        data-testid="dates-booked-reason"
      >
        {locked_choice(@dates_lock)}
      </p>
      <p :for={error <- @errors} class="form-error" role="alert">{error}</p>
    </div>
    """
  end

  defp locked_choice(:held), do: held_reason()

  defp locked_choice(:booked),
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "People have booked these dates, so how they are booked can't be changed."
      )

  @doc """
  Why a setting the dates hold on to cannot change while they are only held
  by a booker who has not finished (`PackageDates.lock/2`): it may lift soon.
  """
  @spec held_reason() :: String.t()
  def held_reason,
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "Someone is booking these dates right now, so this can't be changed. Try again later."
      )

  attr :status, :atom, required: true

  @doc "The line on where a package stands, or nothing while it can be booked."
  @spec package_note(map()) :: Phoenix.LiveView.Rendered.t()
  def package_note(assigns) do
    ~H"""
    <p
      :if={@status}
      class="flex items-start gap-1.5 text-token-sm font-medium text-tymeslot-700"
      role="status"
      data-testid="package-note"
      data-status={@status}
    >
      <.icon
        name={if @status in [:booked, :held], do: "hero-lock-closed", else: "hero-information-circle"}
        class="mt-0.5 h-4 w-4 shrink-0 text-turquoise-600"
      />
      <span>{message(@status)}</span>
    </p>
    """
  end

  @doc "`PackageHandlers.status/2` in words, also what a refused change to the dates says."
  @spec message(atom()) :: String.t()
  def message(:booked),
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "People have booked this package, so dates can't be added or removed. You can still move a date."
      )

  def message(:held),
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "Someone is booking this package right now, so dates can't be added or removed. Try again later. You can still move a date."
      )

  def message(:started),
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "This package has started. Duplicate the meeting type to run it again."
      )

  def message(:too_few),
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "Plan at least two dates to open the package for booking."
      )

  def message(:too_many),
    do:
      dgettext("dashboard_meeting_fixed_dates", "A package can have up to %{max} dates.",
        max: SeriesSettings.count_bounds().last
      )

  def message(:closed),
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "Registration for one of the dates has closed, so the package can't be booked. Edit that date to open it again."
      )
end
