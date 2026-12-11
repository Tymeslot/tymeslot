defmodule TymeslotWeb.Dashboard.CalendarSettings.ProviderConsent do
  @moduledoc """
  Sends the browser to Google's or Microsoft's consent screen from the
  calendar settings: to connect an account, reconnect one, or grant one the
  scope it lacks. Consent can attach any account the user signs in to, so
  each needs a recent sign-in (`Tymeslot.Auth.RecentAuth`); a refusal opens
  `ConfirmIdentityComponent` instead. Connecting starts from the provider
  picker, so its refusal goes through `ConfirmIdentityComponent.request/2`,
  which hides the picker and connects once confirmed.

  The redirect itself is the owning LiveView's, on
  `{:external_redirect, url}`.
  """
  use Gettext, backend: TymeslotWeb.Gettext

  alias Phoenix.LiveView.Socket
  alias Tymeslot.Integrations.Calendar
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Live.Shared.Flash

  @doc """
  Starts connecting a new `provider` account for the socket's user, from the
  provider picker of the calendar settings component the socket belongs to.
  """
  @spec connect(Socket.t(), :google | :outlook) :: Socket.t()
  def connect(socket, provider) do
    case Calendar.initiate_oauth(provider, user_id(socket), auth(socket)) do
      {:error, :reauthentication_required} ->
        ConfirmIdentityComponent.request(
          socket,
          {"connect_provider", %{"provider" => Atom.to_string(provider)}}
        )

      result ->
        follow(result)
        socket
    end
  end

  @doc "Starts reconnecting, or upgrading the scope of, the user's `integration_id`."
  @spec reauthorise(Socket.t(), pos_integer(), :reconnect | :scope_upgrade) :: term()
  def reauthorise(socket, integration_id, :reconnect),
    do:
      socket |> user_id() |> Calendar.initiate_reconnect(integration_id, auth(socket)) |> follow()

  def reauthorise(socket, integration_id, :scope_upgrade) do
    socket
    |> user_id()
    |> Calendar.initiate_scope_upgrade(integration_id, auth(socket))
    |> follow()
  end

  defp user_id(socket), do: socket.assigns.current_user.id
  defp auth(socket), do: [session_token: socket.assigns.session_token]

  defp follow({:ok, url}), do: send(self(), {:external_redirect, url})
  defp follow({:error, :reauthentication_required}), do: ConfirmIdentityComponent.request()
  defp follow({:error, message}) when is_binary(message), do: Flash.error(message)

  defp follow({:error, :not_found}),
    do: Flash.error(dgettext("dashboard_calendar_settings", "Integration not found"))

  defp follow(_other), do: Flash.error(dgettext("dashboard_calendar_settings", "Invalid request"))
end
