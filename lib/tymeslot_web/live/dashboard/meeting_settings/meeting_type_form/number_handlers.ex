defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.NumberHandlers do
  @moduledoc """
  Applies a change to one of `MeetingTypeForm`'s optional numbers, the booking
  limits (`LimitsSection`) and the scheduling rules (`SchedulingRulesSection`),
  and auto-saves.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]

  alias Phoenix.LiveView.Socket
  alias Tymeslot.MeetingTypes.OptionalNumber
  alias TymeslotWeb.Components.CoreComponents.Forms
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.Autosave

  @doc """
  Takes the numbers the event carries into `group`, the assign holding them by
  param name. Each input sends its own value alone, so a number the event does
  not name keeps its current value.

  A number is kept as typed, so its input keeps showing it. One that
  `OptionalNumber` refuses is not saved (`Submission` posts the stored one
  meanwhile) and stays marked unsaved, with the reason beside its input, until
  it is fixed or cleared.
  """
  @spec update(Socket.t(), :booking_limits | :scheduling_rules, map()) :: Socket.t()
  def update(socket, group, params) do
    current = Map.fetch!(socket.assigns, group)
    typed = params |> Map.get("meeting_type", %{}) |> Map.take(Map.keys(current))
    refused = refused(typed)

    errors =
      socket.assigns.form_errors
      |> Map.drop(Enum.map(Map.keys(typed), &String.to_existing_atom/1))
      |> Map.merge(refused)

    socket =
      socket
      |> assign(group, Map.merge(current, typed))
      |> assign(:form_errors, errors)

    if refused == %{},
      do: Autosave.maybe_run(socket),
      else: assign(socket, save_status: :unsaved)
  end

  defp refused(typed) do
    for {name, value} <- typed,
        field = String.to_existing_atom(name),
        {:error, error} <- [OptionalNumber.check(field, value)],
        into: %{},
        do: {field, Forms.translate_error(error)}
  end
end
