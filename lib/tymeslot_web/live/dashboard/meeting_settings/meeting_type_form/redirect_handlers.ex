defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.RedirectHandlers do
  @moduledoc """
  Applies the redirect section's events to `MeetingTypeForm`'s socket and
  auto-saves (`RedirectSection`).

  Without access to the redirect (`booking_redirect_allowed`) the only
  change taken is removing one that is set, which the domain always allows
  (`Tymeslot.MeetingTypes.FormValidation`).
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]

  alias Phoenix.LiveView.Socket
  alias Tymeslot.MeetingTypes.RedirectUrl
  alias TymeslotWeb.Components.CoreComponents.Forms
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.Autosave
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.Validation

  @doc """
  Takes the address as typed. The input sits inside the meeting-type form, so
  the event carries the whole form's params under "meeting_type". What was
  typed is kept, so the input keeps showing it; an address that is not valid
  is not saved (`Submission` posts the stored one meanwhile) and stays marked
  unsaved until it is fixed or cleared, as the approval window does.
  """
  @spec update_url(map(), Socket.t()) :: Socket.t()
  def update_url(_params, %{assigns: %{booking_redirect_allowed: false}} = socket), do: socket

  def update_url(params, socket) do
    raw = params |> Map.get("meeting_type", %{}) |> Map.get("redirect_url", "")
    socket = assign(socket, :redirect_url, raw)

    case RedirectUrl.check(raw) do
      {:ok, _url} ->
        socket |> Validation.clear_error(:redirect_url) |> Autosave.maybe_run()

      {:error, error} ->
        errors =
          Map.put(socket.assigns.form_errors, :redirect_url, Forms.translate_error(error))

        assign(socket, save_status: :unsaved, form_errors: errors)
    end
  end

  @doc "Switches passing the booking's details on and off."
  @spec toggle_pass_details(Socket.t()) :: Socket.t()
  def toggle_pass_details(%{assigns: %{booking_redirect_allowed: false}} = socket), do: socket

  def toggle_pass_details(socket) do
    socket
    |> assign(:redirect_pass_details, not socket.assigns.redirect_pass_details)
    |> Autosave.maybe_run()
  end

  @doc "Removes the address and stops passing details, with or without access."
  @spec remove(Socket.t()) :: Socket.t()
  def remove(socket) do
    socket
    |> assign(redirect_url: "", redirect_pass_details: false)
    |> Validation.clear_error(:redirect_url)
    |> Autosave.maybe_run()
  end
end
