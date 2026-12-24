defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSending.SetupState do
  @moduledoc """
  What `EmailSendingComponent` shows, as changes to its socket: the saved
  identity with an untouched form over it, the acknowledgement modal, and what
  a refusal changes on the page besides its message.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]

  alias Phoenix.LiveView.Socket
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.Settings
  alias Tymeslot.Profiles
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Dashboard.ProfileSettings.EmailSending.{ErrorMessages, FormInput}
  alias TymeslotWeb.Helpers.FormErrors
  alias TymeslotWeb.Hooks.ModalHook
  alias TymeslotWeb.Live.Shared.Flash

  @doc "Shows `settings` as the saved identity, with an untouched form over it."
  @spec apply_settings(Socket.t(), Settings.t() | nil) :: Socket.t()
  def apply_settings(socket, settings) do
    smtp_settings = FormInput.smtp_settings(settings)

    socket
    |> ModalHook.hide_modal(:delete_custom_sender)
    |> assign(
      settings: settings,
      method: method(settings, socket.assigns),
      custom_smtp_open:
        match?(%Settings{enabled: true}, settings) or
          (settings != nil and socket.assigns.custom_smtp_open),
      form_values: FormInput.values(smtp_settings, Profiles.display_name(socket.assigns.profile)),
      from_address_edited: smtp_settings != nil,
      form_errors: %{},
      form_generation: socket.assigns.form_generation + 1,
      notice: nil,
      error_message: nil
    )
  end

  # What setup shows: the saved identity's method, or without one the method
  # last chosen; only ever one the instance offers.
  defp method(settings, %{offered_accounts: offered, method: chosen}) do
    wanted = if settings, do: settings.method, else: chosen
    if wanted in offered, do: wanted, else: :smtp
  end

  @doc """
  Reports a refusal and brings the page in line with what it says.
  `quiet: true` keeps the error inline without a toast, for validation.
  """
  @spec failed(Socket.t(), term(), keyword()) :: Socket.t()
  def failed(socket, reason, opts \\ []) do
    message = ErrorMessages.message(reason, socket.assigns.method)

    socket =
      cond do
        reason in [:stale, :invalid_version, :settings_changed, :not_found] ->
          reload_settings(socket)

        reason == :feature_disabled ->
          socket |> close_acknowledgement() |> assign(:available, false)

        reason == :method_unavailable ->
          assign(socket, offered_accounts: EmailSending.offered_accounts(), method: :smtp)

        reason == :reauthentication_required ->
          ConfirmIdentityComponent.request()
          socket

        true ->
          socket
      end

    if Keyword.get(opts, :quiet, false),
      do: assign(socket, error_message: message, notice: nil),
      else: show_error(socket, message)
  end

  defp reload_settings(socket) do
    case EmailSending.get_settings(socket.assigns.current_user) do
      {:ok, settings} ->
        apply_settings(socket, settings)

      {:error, :not_found} ->
        apply_settings(socket, nil)

      # `failed/3` reports the original failure.
      {:error, _reason} ->
        socket
    end
  end

  @doc "Shows the form's errors beside the submitted values."
  @spec invalid_form(Socket.t(), Ecto.Changeset.t()) :: Socket.t()
  def invalid_form(socket, changeset) do
    socket
    |> assign(
      form_values: FormInput.values(changeset),
      form_errors: FormErrors.to_map(changeset),
      form_generation: socket.assigns.form_generation + 1
    )
    |> show_error(ErrorMessages.message(:invalid_settings, :smtp))
  end

  # The toast announces the error; the inline copy stays for reference and
  # carries no live-region role, so a screen reader hears it once.
  defp show_error(socket, message) do
    socket
    |> assign(error_message: message, notice: nil)
    |> Flash.put_flash(:error, message)
  end

  @doc "Asks the owner to acknowledge how custom sending works."
  @spec open_acknowledgement(Socket.t()) :: Socket.t()
  def open_acknowledgement(socket),
    do: ModalHook.show_modal(socket, :custom_sender_acknowledgement, %{understood: false})

  @doc "Closes the acknowledgement modal, whatever was ticked in it."
  @spec close_acknowledgement(Socket.t()) :: Socket.t()
  def close_acknowledgement(socket),
    do: ModalHook.hide_modal(socket, :custom_sender_acknowledgement)
end
