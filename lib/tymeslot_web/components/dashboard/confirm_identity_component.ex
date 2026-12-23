defmodule TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent do
  @moduledoc """
  The dialog that asks a signed-in user to confirm who they are before a
  change `Tymeslot.Auth.RecentAuth` guards: one that could send their mail,
  bookings, calendar data or payments somewhere else.

  One instance lives in each LiveView that hosts such changes (the dashboard
  and onboarding), rendered with the assigns `TymeslotWeb.Hooks.RecentAuthHook`
  provides. A component whose change came back
  `{:error, :reauthentication_required}` calls `request/0`, which opens it;
  the dialog explains itself, so the caller shows nothing else. A change
  submitted from a dialog of its own calls `request/2` instead, so the two
  dialogs never stack: the caller's dialog steps aside while this one is open,
  comes back when it closes, and its submission is repeated once confirmed.

  How the user confirms follows `RecentAuth.confirmation_method/1`:

    * with a password, they re-enter it here, which restarts the window for
      this session; they then repeat the change, which after `request/2`
      is done for them.
    * without one, they sign in again with a provider linked to the account
      and come back to the page they were on (`TymeslotWeb.Plugs.ReturnTo`);
      what they had typed is not kept.
    * with neither, the dialog says that only the operator of the instance
      can help (see `RecentAuth.confirmation_method/1`).
  """

  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Phoenix.LiveView.JS
  alias Phoenix.LiveView.Socket
  alias Tymeslot.Auth
  alias Tymeslot.Auth.{RecentAuth, Validation}
  alias TymeslotWeb.Hooks.ModalHook
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Plugs.ReturnTo

  @id "confirm-identity"

  @doc "The id the dialog is rendered with."
  @spec id() :: String.t()
  def id, do: @id

  @doc """
  Opens the dialog. Call it from any LiveView or component process that
  renders it, when a guarded change was refused for want of a recent sign-in.
  """
  @spec request() :: :ok
  def request, do: send_update(__MODULE__, id: @id, action: :open)

  @doc """
  Opens the dialog for a change submitted from a live component's own dialog,
  and returns that component's socket with `retry`, the submission to repeat,
  as its `:awaiting_identity` assign.

  The caller hides its dialog while `:awaiting_identity` is set, keeping
  everything typed in its assigns. When this dialog closes, the caller
  receives `update(%{identity_confirmed: boolean}, socket)` and hands it to
  `resume/3`.
  """
  @spec request(Socket.t(), {String.t(), map()}) :: Socket.t()
  def request(%Socket{assigns: %{myself: myself}} = socket, {event, params} = retry)
      when is_binary(event) and is_map(params) do
    send_update(__MODULE__, id: @id, action: :open, resume: myself)
    assign(socket, :awaiting_identity, retry)
  end

  @doc """
  Ends the wait `request/2` started: clears `:awaiting_identity`, which brings
  the caller's dialog back, and once the user has confirmed, repeats the
  submission through `handle_event`, the caller's own `handle_event/3`.
  """
  @spec resume(
          Socket.t(),
          boolean(),
          (String.t(), map(), Socket.t() -> {:noreply, Socket.t()})
        ) :: {:ok, Socket.t()}
  def resume(socket, confirmed?, handle_event) do
    retry = socket.assigns[:awaiting_identity]
    socket = assign(socket, :awaiting_identity, nil)

    case {confirmed?, retry} do
      {true, {event, params}} ->
        {:noreply, socket} = handle_event.(event, params, socket)
        {:ok, socket}

      _other ->
        {:ok, socket}
    end
  end

  @doc """
  Whether the socket's session (its `:current_user` and `:session_token`
  assigns) signed in recently enough for a guarded change; when it did not,
  opens the dialog as `request/0` does.

  For the step that starts such a change (opening a connection form), so a
  user confirms before typing anything rather than after: a passwordless one
  leaves the page to confirm. The context still checks again when the
  change is saved.
  """
  @spec recent_or_request(Phoenix.LiveView.Socket.t()) :: boolean()
  def recent_or_request(%{assigns: assigns}) do
    recent = RecentAuth.recent?(assigns.current_user.id, assigns[:session_token])
    unless recent, do: request()
    recent
  end

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     socket
     |> ModalHook.mount_modal(confirm_identity: false)
     |> assign(error: nil, resume: nil, return_to: nil, client_ip: nil, user_agent: nil)}
  end

  # A request replacing one still open lets the earlier caller's dialog back.
  @impl Phoenix.LiveComponent
  def update(%{action: :open} = assigns, socket) do
    if socket.assigns.resume not in [nil, assigns[:resume]],
      do: notify(socket.assigns.resume, false)

    {:ok,
     socket
     |> assign(error: nil, resume: assigns[:resume])
     |> ModalHook.show_modal(
       :confirm_identity,
       RecentAuth.confirmation_method(socket.assigns.current_user)
     )}
  end

  def update(assigns, socket) do
    {:ok,
     assign(
       socket,
       Map.take(assigns, [:id, :current_user, :session_token, :return_to, :client_ip, :user_agent])
     )}
  end

  @impl Phoenix.LiveComponent
  def handle_event("confirm_identity_password", params, socket) do
    if socket.assigns.show_confirm_identity_modal do
      password = get_in(params, ["confirm_identity", "password"])

      case RecentAuth.confirm_password(
             socket.assigns.current_user,
             socket.assigns.session_token,
             password,
             ip: socket.assigns.client_ip,
             user_agent: socket.assigns.user_agent
           ) do
        # A change waiting in another dialog goes ahead and reports itself.
        :ok when is_nil(socket.assigns.resume) ->
          {:noreply,
           socket
           |> close(true)
           |> Flash.put_flash(
             :info,
             dgettext("account", "Thanks, that's confirmed. You can now make your change.")
           )}

        :ok ->
          {:noreply, close(socket, true)}

        {:error, reason} ->
          {:noreply, assign(socket, :error, error_message(reason))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("cancel_confirm_identity", _params, socket),
    do: {:noreply, close(socket, false)}

  defp close(socket, confirmed?) do
    if socket.assigns.resume, do: notify(socket.assigns.resume, confirmed?)

    socket
    |> assign(error: nil, resume: nil)
    |> ModalHook.hide_modal(:confirm_identity)
  end

  defp notify(caller, confirmed?), do: send_update(caller, identity_confirmed: confirmed?)

  defp error_message(reason) when reason in [:missing_password, :invalid_password],
    do: Validation.current_password_message(reason)

  defp error_message({:rate_limited, message}), do: message

  defp error_message(:password_auth_disabled), do: Auth.error_message(:password_auth_disabled)

  defp error_message(:session_expired),
    do: dgettext("auth", "Your session has expired. Please log in again.")

  defp provider_path(%{slug: slug}, return_to),
    do: ReturnTo.login_path(return_to, "/auth/" <> slug)

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <.modal
        :if={@show_confirm_identity_modal}
        id="confirm-identity-modal"
        show={true}
        size={:small}
        on_cancel={JS.push("cancel_confirm_identity", target: @myself)}
      >
        <:header>{dgettext("account", "Confirm it's you")}</:header>
        <:subtitle>
          {dgettext(
            "account",
            "This change can send your emails, bookings, calendar data or payments somewhere else, so it needs a recent sign-in."
          )}
        </:subtitle>

        <%= case @confirm_identity_modal_data do %>
          <% :password -> %>
            <form
              id="confirm-identity-form"
              phx-submit="confirm_identity_password"
              phx-target={@myself}
              novalidate
            >
              <.input
                id="confirm-identity-password"
                name="confirm_identity[password]"
                type="password"
                label={dgettext("account", "Your password")}
                value=""
                required
                autocomplete="current-password"
                errors={if @error, do: [@error], else: []}
              />
            </form>
          <% {:providers, providers} -> %>
            <div class="space-y-4">
              <p>
                {dgettext(
                  "account",
                  "Sign in again with the account you use for Tymeslot. You'll come back to this page afterwards; anything you typed and didn't save will need entering again."
                )}
              </p>
              <div class="flex flex-wrap gap-3">
                <.action_link
                  :for={provider <- providers}
                  href={provider_path(provider, @return_to)}
                  variant={:secondary}
                  data-testid={"confirm-identity-#{provider.slug}"}
                >
                  {dgettext("account", "Sign in again with %{provider}", provider: provider.name)}
                </.action_link>
              </div>
            </div>
          <% :unavailable -> %>
            <p>
              {dgettext(
                "account",
                "Your account has no password, and the sign-in service you signed up with has been switched off. Only the operator of this Tymeslot instance can help, so please contact them."
              )}
            </p>
        <% end %>

        <:footer>
          <.action_button
            variant={:secondary}
            phx-click={JS.push("cancel_confirm_identity", target: @myself)}
          >
            {dgettext("account", "Cancel")}
          </.action_button>
          <.action_button
            :if={@confirm_identity_modal_data == :password}
            type="submit"
            form="confirm-identity-form"
            data-testid="confirm-identity-submit"
          >
            {dgettext("account", "Confirm")}
          </.action_button>
        </:footer>
      </.modal>
    </div>
    """
  end
end
