defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.OptionCard do
  @moduledoc """
  One option of a short choice in the meeting-type form, as a card with an
  icon, a title and a sentence on what it means: how a series is timed
  (`SeriesSection`), and how fixed dates are booked (`PackageChoice`).

  The cards of one choice sit in a labelled `role="group"`. A card that
  cannot be picked is disabled, with the reason under it when it has one of
  its own.
  """

  use TymeslotWeb, :html

  attr :id, :string, required: true
  attr :testid, :string, required: true
  attr :selected, :boolean, required: true
  attr :disabled, :boolean, default: false
  attr :reason, :string, default: nil, doc: "why this option cannot be picked"
  attr :icon, :string, required: true
  attr :title, :string, required: true
  attr :description, :string, required: true
  attr :rest, :global, doc: "the click's `phx-` attributes"

  @spec option_card(map()) :: Phoenix.LiveView.Rendered.t()
  def option_card(assigns) do
    ~H"""
    <div class="space-y-1">
      <button
        type="button"
        id={@id}
        data-testid={@testid}
        disabled={@disabled}
        aria-pressed={to_string(@selected)}
        aria-describedby={@reason && "#{@id}-reason"}
        class={[
          "flex h-full w-full items-start gap-3 rounded-token-xl border-2 p-4 text-left transition-all",
          "focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-turquoise-400",
          @selected && "border-turquoise-500 bg-turquoise-50",
          not @selected && "border-tymeslot-100 bg-white",
          (not @selected and not @disabled) && "hover:border-turquoise-300",
          @disabled && "cursor-not-allowed opacity-60"
        ]}
        {@rest}
      >
        <.icon name={@icon} class="mt-0.5 h-5 w-5 shrink-0 text-turquoise-600" />
        <span class="block min-w-0 flex-1 space-y-1">
          <span class="block text-token-sm font-semibold text-tymeslot-800">{@title}</span>
          <span class="block text-token-sm text-tymeslot-600">{@description}</span>
        </span>
        <.icon
          :if={@selected}
          name="hero-check-circle-solid"
          class="mt-0.5 h-5 w-5 shrink-0 text-turquoise-600"
        />
      </button>
      <p
        :if={@reason}
        id={"#{@id}-reason"}
        class="text-token-sm font-medium text-tymeslot-700"
        data-testid={"#{@testid}-reason"}
      >
        {@reason}
      </p>
    </div>
    """
  end
end
