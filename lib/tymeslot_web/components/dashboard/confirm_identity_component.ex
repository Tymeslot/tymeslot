defmodule TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent do
  @moduledoc """
  The dialog that asks a signed-in user to confirm who they are before a
  change `Tymeslot.Auth.RecentAuth` guards: one that could send their mail,
  bookings or calendar data somewhere else.

  One instance lives in each LiveView that hosts such changes (the dashboard
  and onboarding), rendered with the assigns `TymeslotWeb.Hooks.RecentAuthHook`
  provides. A component whose change came back
  `{:error, :reauthentication_required}` calls `request/0`, which opens it;
  the dialog explains itself, so the caller shows nothing else.

  How the user confirms follows `RecentAuth.confirmation_method/1`:

    * with a password, they re-enter it here, which restarts the window for
      this session; they then repeat the change.
    * without one, they sign in again with a provider linked to the account
      and come back to the page they were on (`TymeslotWeb.Plugs.ReturnTo`);
      what they had typed is not kept.
    * with neither, the dialog says how to set a password.
  """

  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Phoenix.LiveView.JS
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
     |> assign(error: nil, return_to: nil, client_ip: nil, user_agent: nil)}
  end

  @impl Phoenix.LiveComponent
  def update(%{action: :open}, socket) do
    {:ok,
     socket
     |> assign(:error, nil)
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
        :ok ->
          {:noreply,
           socket
           |> close()
           |> Flash.put_flash(
             :info,
             dgettext("account", "Thanks, that's confirmed. You can now make your change.")
           )}

        {:error, reason} ->
          {:noreply, assign(socket, :error, error_message(reason))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("cancel_confirm_identity", _params, socket),
    do: {:noreply, close(socket)}

  defp close(socket) do
    socket
    |> assign(:error, nil)
    |> ModalHook.hide_modal(:confirm_identity)
  end

  defp error_message(reason) when reason in [:missing_password, :invalid_password],
    do: Validation.current_password_message(reason)

  defp error_message({:rate_limited, message}), do: message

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
            "This change can send your emails, bookings or calendar data somewhere else, so it needs a recent sign-in."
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
                "Your account has no password, and the service you signed up with is not available for signing in at the moment. Set a password with the \"Forgot password\" link on the sign-in page, then try again."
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
