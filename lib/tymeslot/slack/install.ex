defmodule Tymeslot.Slack.Install do
  @moduledoc """
  Starts and finishes the Slack app install: hands out the authorize URL,
  then verifies the OAuth callback Slack redirected back with and stores the
  workspace install as a pending integration awaiting its channel. Reached
  through `Tymeslot.Slack.initiate_oauth/2`, `Tymeslot.Slack.complete_oauth/2`
  and `Tymeslot.Slack.complete_oauth_callback/4`; the protocol itself
  (authorize URL, state token, code exchange) is `Tymeslot.Slack.OAuth`.

  The start checks for a recent sign-in, and so does picking the channel
  afterwards (`Tymeslot.Slack.set_channel/3`); the callback does not. The
  state token it verifies is signed for the user and handed out by the start
  alone, so a callback that verifies is the end of a flow that passed the
  check.
  """

  alias Tymeslot.Auth
  alias Tymeslot.Features
  alias Tymeslot.Repo
  alias Tymeslot.Slack
  alias Tymeslot.Slack.{OAuth, SlackIntegrationSchema, SlackQueries}
  alias Tymeslot.Utils.UrlBuilder

  @callback_path "/api/slack/oauth/callback"

  @doc "The URL Slack redirects back to once the user has approved the install."
  @spec redirect_uri() :: String.t()
  def redirect_uri, do: UrlBuilder.build_url(@callback_path)

  @doc """
  The Slack authorize URL to send `user_id`'s browser to, carrying a state
  token signed for them. Refused before anything is signed when OAuth is not
  configured on this deployment, the plan lacks automations, or the session
  (`opts[:session_token]`) did not sign in recently.
  """
  @spec initiate_oauth(integer(), keyword()) ::
          {:ok, String.t()}
          | {:error,
             :oauth_unavailable
             | :reauthentication_required
             | Features.access_error()}
  def initiate_oauth(user_id, opts) do
    with :ok <- check_oauth_available(),
         :ok <- Features.check_access(user_id, :automations_allowed),
         :ok <- Auth.require_recent_authentication(user_id, opts[:session_token]) do
      {:ok, OAuth.authorize_url(user_id, redirect_uri())}
    end
  end

  @doc """
  Persists a partial OAuth-completed integration record using `oauth_init_changeset/2`.

  Takes the install map returned by `Tymeslot.Slack.OAuth.exchange_code/2`
  and maps it onto the integration: the display name defaults to the workspace
  name so the dashboard has something to show before the user edits it, and
  the integration subscribes to every event until the user prunes the list.

  The returned integration is in `:pending_oauth` status until
  `Tymeslot.Slack.set_channel/3` is called with the user's channel selection.
  """
  @spec complete_oauth(integer(), OAuth.install()) ::
          {:ok, SlackIntegrationSchema.t()}
          | {:error,
             Ecto.Changeset.t()
             | :insufficient_plan
             | :feature_access_checker_failed
             | :feature_disabled}
  def complete_oauth(user_id, install) do
    if Slack.slack_enabled?() do
      with :ok <- Features.check_access(user_id, :automations_allowed) do
        stub_attrs = install_to_attrs(user_id, install)

        transaction_result =
          Repo.transaction(fn ->
            SlackQueries.delete_pending_stubs(user_id)

            case SlackQueries.create_oauth_stub(stub_attrs) do
              {:ok, integration} -> integration
              {:error, changeset} -> Repo.rollback(changeset)
            end
          end)

        case transaction_result do
          {:ok, integration} -> {:ok, integration}
          {:error, %Ecto.Changeset{} = changeset} -> {:error, changeset}
          {:error, reason} -> {:error, reason}
        end
      end
    else
      {:error, :feature_disabled}
    end
  end

  @doc """
  Completes the OAuth flow Slack redirected back with: checks that OAuth is
  still available (the operator may have removed the Slack app credentials
  since the flow started), verifies the signed `state` was issued to
  `user_id`, exchanges `code`, and stores the pending integration.

  Returns tagged errors for every refusal, never raises.
  """
  @spec complete_oauth_callback(integer(), String.t(), String.t(), String.t()) ::
          {:ok, SlackIntegrationSchema.t()}
          | {:error,
             :oauth_unavailable
             | :invalid_state
             | :expired_state
             | :user_mismatch
             | term()}
  def complete_oauth_callback(user_id, code, state, redirect_uri) do
    with :ok <- check_oauth_available(),
         {:ok, state_user_id} <- OAuth.verify_state(state),
         :ok <- state_issued_to(state_user_id, user_id),
         {:ok, install} <- OAuth.exchange_code(code, redirect_uri) do
      complete_oauth(user_id, install)
    end
  end

  defp check_oauth_available do
    if Slack.oauth_mode_available?(), do: :ok, else: {:error, :oauth_unavailable}
  end

  defp state_issued_to(user_id, user_id), do: :ok
  defp state_issued_to(_state_user_id, _user_id), do: {:error, :user_mismatch}

  defp install_to_attrs(user_id, install) do
    %{
      user_id: user_id,
      app_mode: :oauth,
      name: install[:team_name] || "Slack",
      bot_token: install[:bot_token],
      team_id: install[:team_id],
      team_name: install[:team_name],
      authed_user_id: install[:authed_user_id],
      scope: install[:scope],
      events: Slack.default_events_for_new_integration()
    }
  end
end
