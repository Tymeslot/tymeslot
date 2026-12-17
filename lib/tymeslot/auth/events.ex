defmodule Tymeslot.Auth.Events do
  @moduledoc """
  The account events Auth announces over `Tymeslot.PubSub`: a completed
  sign-up, and a request to delete an account.

  The topic name is private to this module. Subscribers go through
  `Tymeslot.Auth.subscribe_to_user_registrations/0`, which re-exports
  `subscribe_to_user_registrations/0` below, rather than resolving the PubSub
  server and spelling a topic themselves, so renaming the topic here cannot
  silently orphan a subscriber.
  """

  alias Tymeslot.Infrastructure.Logging.LogFormat

  require Logger

  # The topic every user-registration event is published on.
  @user_registered_topic "auth:user_registered"

  @doc """
  Broadcasts a user registration event via PubSub.

  The event names the account, its provider and how it was created
  (`method`: `:password`, `:oauth` or `:invitation`), and nothing more: every
  subscriber in the node receives it, so it carries no credentials, contact
  details or request data. Whatever needs the sign-up's metadata gets it from
  the registration hook instead. Without a `method`, one is read from the
  provider: a social provider is `:oauth`, anything else `:password`.

  ## Example
      Tymeslot.Auth.Events.broadcast_user_registered(user, :password)
  """
  @spec broadcast_user_registered(
          %{
            :id => term(),
            :provider => term(),
            optional(atom()) => term()
          },
          :password | :oauth | :invitation | nil
        ) :: :ok
  def broadcast_user_registered(%{id: user_id, provider: provider}, method \\ nil) do
    message =
      {:user_registered,
       %{user_id: user_id, provider: provider, method: method || method_of(provider)}}

    case Phoenix.PubSub.broadcast(Tymeslot.PubSub, @user_registered_topic, message) do
      :ok ->
        Logger.info("Broadcasted user_registered event", user_id: user_id)

      {:error, reason} ->
        Logger.warning("Failed to broadcast user_registered event",
          reason: LogFormat.reason(reason)
        )
    end

    :ok
  end

  @doc """
  Subscribes the calling process to user-registration events.

  Every account that completes registration arrives in the caller's mailbox as
  `{:user_registered, %{user_id: user_id, provider: provider, method: method}}`. Returns
  `{:error, reason}` rather than raising when no PubSub server is running, so
  the caller decides whether a missing subscription is fatal.
  """
  @spec subscribe_to_user_registrations() :: :ok | {:error, term()}
  def subscribe_to_user_registrations do
    case Process.whereis(Tymeslot.PubSub) do
      nil ->
        Logger.warning("No PubSub server found, skipping subscribe",
          topic: @user_registered_topic
        )

        {:error, :no_pubsub_server}

      _pid ->
        Phoenix.PubSub.subscribe(Tymeslot.PubSub, @user_registered_topic)
    end
  rescue
    # Phoenix.PubSub.subscribe/2 raises when the server is named but its
    # registry is not running (a race against application start).
    error -> {:error, error}
  end

  @doc """
  Tells every LiveView of `user_id` that the account has been asked to be
  deleted, so a tab still showing its data leaves (see
  `TymeslotWeb.Hooks.AuthLiveSessionHook`). Delivered as
  `{:account_deletion_requested, user_id}`.
  """
  @spec broadcast_account_deletion_requested(pos_integer()) :: :ok
  def broadcast_account_deletion_requested(user_id) do
    case Phoenix.PubSub.broadcast(
           Tymeslot.PubSub,
           account_topic(user_id),
           {:account_deletion_requested, user_id}
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to broadcast account deletion request",
          user_id: user_id,
          reason: LogFormat.reason(reason)
        )

        :ok
    end
  end

  @doc "Subscribes the calling process to events about one account."
  @spec subscribe_to_account(pos_integer()) :: :ok | {:error, term()}
  def subscribe_to_account(user_id),
    do: Phoenix.PubSub.subscribe(Tymeslot.PubSub, account_topic(user_id))

  defp account_topic(user_id), do: "auth:account:#{user_id}"

  defp method_of(provider) when provider in [nil, "email"], do: :password
  defp method_of(_social_provider), do: :oauth
end
