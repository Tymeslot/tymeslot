defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.Creation do
  @moduledoc """
  The one explicit save in the meeting-type editor: creating the record.

  Auto-save needs a record to save into, so while a meeting type is new the
  editor shows only its Details tab and a "Create meeting type" button. That
  button lands here. On success the form switches in place to edit mode on
  the same component, so the organiser carries straight on to the other tabs
  with auto-save in charge; the parent `ServiceSettingsComponent` is told
  through `send_update/2` so it treats the new record as the one being
  edited. On failure the errors stay on the Details tab as inline field
  errors, or as a flash for failures that belong to no field.

  The record is built from the same socket state auto-save serialises
  (`Submission.build_params/1`), so the settings the other tabs default to
  for a new meeting type (one in-person location, the default reminder, the
  default schedule) are exactly what gets stored.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Phoenix.Component
  alias Phoenix.LiveView
  alias Tymeslot.AccountLimits.AccountTotals
  alias Tymeslot.Security.RateLimiter
  alias TymeslotWeb.Dashboard.MeetingSettings.Helpers
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.FormView
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.LengthsField
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.SlotIntervalField
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.Submission
  alias TymeslotWeb.Helpers.ContextErrors
  alias TymeslotWeb.Helpers.FormErrors
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Live.Shared.RateLimit

  # The Details fields the create submit posts. Each input already reports its
  # value through a debounced phx-change, but a click on "Create" can arrive
  # before the last of those, so the posted values win.
  @detail_fields ~w(name duration extra_lengths slot_interval description)

  @doc """
  Creates the meeting type from the form's current state, merged with the
  Details values posted by the submit.
  """
  @spec run(LiveView.Socket.t(), map()) :: LiveView.Socket.t()
  def run(socket, posted_params) do
    user = socket.assigns.current_user

    case RateLimiter.check(:meeting_type_write, user.id) do
      # The editor has no other way to say why "Create" did nothing.
      {:error, :invalid_user_id} ->
        Flash.error(error_message(:invalid_user_id))
        socket

      check ->
        RateLimit.with_rate_limit(check, socket, fn -> create(socket, user, posted_params) end,
          reply: :socket
        )
    end
  end

  defp create(socket, user, posted_params) do
    socket = merge_posted_details(socket, posted_params)

    socket.assigns
    |> Submission.build_params()
    |> Submission.persist(Helpers.get_security_metadata(socket), nil, user)
    |> apply_result(socket)
  end

  defp merge_posted_details(socket, posted_params) do
    posted =
      posted_params
      |> LengthsField.fold_params(socket.assigns.form_data)
      |> Map.take(@detail_fields)
      |> drop_interval_mode_sentinel()

    Component.assign(socket, :form_data, Map.merge(socket.assigns.form_data, posted))
  end

  # The interval dropdown's "Custom…" entry names a mode, not a duration (see
  # `MeetingTypeForm`'s validate handler), so it never stands in for the
  # value: whatever the form already holds is kept.
  defp drop_interval_mode_sentinel(%{"slot_interval" => value} = posted) do
    if value == SlotIntervalField.custom_interval_option(),
      do: Map.delete(posted, "slot_interval"),
      else: posted
  end

  defp drop_interval_mode_sentinel(posted), do: posted

  @doc """
  Applies the outcome of a create to the form: on success the form switches
  to edit mode on the new record and the parent is told; on failure the
  errors land on the form, with a flash for those that name no field.
  """
  @spec apply_result(
          {:ok, Ecto.Schema.t()} | {:error, {:invalid_form, map()} | Ecto.Changeset.t() | term()},
          LiveView.Socket.t()
        ) :: LiveView.Socket.t()
  def apply_result({:ok, meeting_type}, socket) do
    LiveView.send_update(socket.assigns.parent_myself, meeting_type_created: meeting_type)
    Flash.info(dgettext("dashboard_meeting_form", "Meeting type created"))

    # The "Create meeting type" button the organiser pressed is replaced by
    # the auto-save footer, which would drop focus to the page body. Hand it
    # to the selected tab instead, now that the whole strip is enabled.
    socket
    |> Component.assign(
      type: meeting_type,
      is_edit: true,
      form_errors: %{},
      save_status: :saved
    )
    |> LiveView.push_event("focus", %{id: FormView.tab_element_id(socket.assigns.active_tab)})
  end

  def apply_result({:error, {:invalid_form, errors}}, socket) do
    Component.assign(socket, :form_errors, errors)
  end

  def apply_result({:error, %Ecto.Changeset{} = changeset}, socket) do
    Component.assign(socket, :form_errors, FormErrors.to_map(changeset))
  end

  def apply_result({:error, {:total_reached, _kind} = refusal}, socket) do
    Flash.error(AccountTotals.message(refusal))
    socket
  end

  # A check that could not be made refuses the whole save without naming a
  # field.
  def apply_result({:error, :feature_access_checker_failed = reason}, socket) do
    Flash.error(error_message(reason))
    socket
  end

  def apply_result({:error, reason}, socket) do
    Flash.error(error_message(reason))
    Component.assign(socket, :form_errors, ContextErrors.format_context_error(reason))
  end

  defp error_message(:video_integration_required),
    do: dgettext("dashboard_meeting_form", "Please select a video provider for video meetings")

  defp error_message(:invalid_duration),
    do: dgettext("dashboard_meeting_form", "Duration must be a valid number")

  defp error_message(:invalid_price),
    do: dgettext("dashboard_meeting_form", "Enter a valid price for this meeting type")

  defp error_message(:custom_questions_not_allowed),
    do: ContextErrors.custom_questions_not_allowed_message()

  defp error_message(:group_bookings_not_allowed),
    do: ContextErrors.group_bookings_not_allowed_message()

  defp error_message(:recurring_bookings_not_allowed),
    do: ContextErrors.recurring_bookings_not_allowed_message()

  defp error_message(:booking_redirect_not_allowed),
    do: ContextErrors.booking_redirect_not_allowed_message()

  defp error_message(:meeting_payments_not_allowed),
    do: ContextErrors.meeting_payments_not_allowed_message()

  defp error_message(:meeting_payments_disabled),
    do: ContextErrors.meeting_payments_disabled_message()

  defp error_message(:feature_access_checker_failed),
    do:
      dgettext(
        "dashboard_meeting_form",
        "Unable to verify subscription status. Please try again."
      )

  defp error_message(_reason),
    do: dgettext("dashboard_meeting_form", "Failed to save meeting type")
end
