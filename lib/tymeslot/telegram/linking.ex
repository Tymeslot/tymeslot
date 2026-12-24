defmodule Tymeslot.Telegram.Linking do
  @moduledoc """
  Links a Telegram chat to an integration through the installation's shared
  bot.

  The host opens a deep link carrying a one-off token, and the chat that sends
  that token to the bot becomes the integration's chat. Until then the
  integration is a setup stub without a chat. An integration using its owner's
  own bot is never linked this way; its chat comes from the form.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AppEnv
  alias Tymeslot.Auth
  alias Tymeslot.Features
  alias Tymeslot.Repo
  alias Tymeslot.Security.Token
  alias Tymeslot.Telegram.ChannelReport
  alias Tymeslot.Telegram.Installation
  alias Tymeslot.Telegram.TelegramIntegrationSchema
  alias Tymeslot.Telegram.TelegramQueries

  @link_token_ttl_ms :timer.minutes(10)

  @typedoc "A new setup stub with the deep link that links a chat to it."
  @type start_result ::
          {:ok, TelegramIntegrationSchema.t(), String.t()}
          | {:error,
             :feature_disabled
             | :own_bot_mode
             | :insufficient_plan
             | :feature_access_checker_failed
             | :reauthentication_required
             | Ecto.Changeset.t()}

  @doc """
  How long a link token stays valid after it is issued, in milliseconds.
  """
  @spec link_token_ttl_ms() :: pos_integer()
  def link_token_ttl_ms, do: @link_token_ttl_ms

  @doc """
  Starts linking a new Telegram chat through the shared bot.

  Access and a recent sign-in (`opts[:session_token]`, see `Tymeslot.Telegram`) are
  checked before anything is written. The user's never-linked setup stubs are
  then replaced by a fresh one holding a new link token, in one transaction.
  The default name is translated in the calling process's locale.
  """
  @spec start_link_flow(integer(), keyword()) :: start_result()
  def start_link_flow(user_id, opts \\ []) do
    with :ok <- check_link_flow_access(user_id),
         :ok <- require_recent_auth(user_id, opts),
         {:ok, stub} <- replace_pending_stubs(user_id) do
      {:ok, stub, build_deep_link(stub.link_token)}
    end
  end

  @doc """
  Discards a setup stub the user abandoned. Does nothing if the stub has been
  linked since it was loaded, or no longer exists.
  """
  @spec discard_pending(TelegramIntegrationSchema.t()) :: :ok
  def discard_pending(%TelegramIntegrationSchema{id: id, user_id: user_id}) do
    TelegramQueries.delete_pending_stub(id, user_id)
    :ok
  end

  @spec generate_link_token() :: String.t()
  def generate_link_token do
    Token.generate(24)
  end

  @doc """
  Issues `integration` a new link token, for a link that expired before a
  chat used it. Needs a recent sign-in (`opts[:session_token]`, see
  `Tymeslot.Telegram`): the token links whichever chat sends it to the bot.
  """
  @spec refresh_link_token(TelegramIntegrationSchema.t(), keyword()) ::
          {:ok, String.t()}
          | {:error, :not_found | :reauthentication_required | Ecto.Changeset.t()}
  def refresh_link_token(%TelegramIntegrationSchema{} = integration, opts \\ []) do
    token = generate_link_token()

    with :ok <- require_recent_auth(integration.user_id, opts),
         {:ok, _updated} <- TelegramQueries.update_link_state(integration, %{link_token: token}) do
      {:ok, token}
    end
  end

  @spec build_deep_link(String.t()) :: String.t()
  def build_deep_link(token) do
    bot_username = AppEnv.get_env(:tymeslot, :telegram_bot_username, "TymeslotBot")
    "https://t.me/#{bot_username}?start=#{token}"
  end

  @spec handle_start_payload(String.t(), String.t() | integer()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, atom() | Ecto.Changeset.t()}
  def handle_start_payload(token, chat_id) do
    chat_id_str = to_string(chat_id)
    issued_after = DateTime.add(DateTime.utc_now(), -@link_token_ttl_ms, :millisecond)

    case TelegramQueries.find_by_link_token(token, issued_after) do
      {:ok, %TelegramIntegrationSchema{bot_mode: :shared} = integration} ->
        case TelegramQueries.update_link_state(integration, %{
               chat_id: chat_id_str,
               link_token: nil
             }) do
          {:ok, updated} ->
            ChannelReport.linked(updated)

            Phoenix.PubSub.broadcast(
              Tymeslot.PubSub,
              "telegram_link:#{updated.user_id}",
              {:telegram_linked, integration.id, chat_id_str}
            )

            {:ok, updated}

          error ->
            error
        end

      {:ok, _integration} ->
        {:error, :wrong_bot_mode}

      {:error, :not_found} ->
        {:error, :not_found}
    end
  end

  @spec disconnect_integration(TelegramIntegrationSchema.t()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, :own_bot_mode | :not_found}
  def disconnect_integration(%TelegramIntegrationSchema{bot_mode: :own}),
    do: {:error, :own_bot_mode}

  def disconnect_integration(%TelegramIntegrationSchema{} = integration) do
    integration
    |> TelegramQueries.update_link_state(%{chat_id: nil})
    |> ChannelReport.unlinked(integration)
  end

  @doc """
  Clears a shared-bot integration's chat and issues a new link token, so a
  chat can be linked to it again. Needs a recent sign-in
  (`opts[:session_token]`, see `Tymeslot.Telegram`).
  """
  @spec reconnect_integration(TelegramIntegrationSchema.t(), keyword()) ::
          {:ok, TelegramIntegrationSchema.t(), String.t()}
          | {:error, :own_bot_mode | :not_found | :reauthentication_required | Ecto.Changeset.t()}
  def reconnect_integration(integration, opts \\ [])

  def reconnect_integration(%TelegramIntegrationSchema{bot_mode: :own}, _opts),
    do: {:error, :own_bot_mode}

  def reconnect_integration(%TelegramIntegrationSchema{} = integration, opts) do
    token = generate_link_token()

    with :ok <- require_recent_auth(integration.user_id, opts),
         {:ok, updated} <-
           TelegramQueries.update_link_state(integration, %{chat_id: nil, link_token: token}) do
      {:ok, updated, build_deep_link(token)}
    end
  end

  defp require_recent_auth(user_id, opts),
    do: Auth.require_recent_authentication(user_id, opts[:session_token])

  defp check_link_flow_access(user_id) do
    cond do
      not Installation.telegram_enabled?() -> {:error, :feature_disabled}
      not Installation.shared_bot_mode?() -> {:error, :own_bot_mode}
      true -> Features.check_access(user_id, :automations_allowed)
    end
  end

  defp replace_pending_stubs(user_id) do
    attrs = %{
      user_id: user_id,
      bot_mode: :shared,
      name: dgettext("dashboard_automation_chat", "My Telegram"),
      # New bookings, single and series alike: a series sends its own
      # event, never `meeting.created`, so it would otherwise go unheard.
      events: ["meeting.created", "meeting.series_created"]
    }

    Repo.transaction(fn ->
      TelegramQueries.delete_pending_stubs(user_id)

      case TelegramQueries.create_link_stub(attrs, generate_link_token()) do
        {:ok, stub} -> stub
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end
end
