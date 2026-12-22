defmodule Tymeslot.EmailSending.Microsoft do
  @moduledoc """
  Connects the Microsoft account a user's booking emails are sent from.

  `start/2` returns Microsoft's consent page, asking for permission to send
  and nothing else: a calendar connection to the same account is separate, and
  neither touches the other's access. `complete/3` takes the code Microsoft
  sends back with, sends a test message through the account, and only then
  saves it, switched on, in place of whatever identity the owner had. A
  connection that fails at any point leaves that identity as it was.

  A connection needs what testing an SMTP server needs: a verified owner with
  access to the feature who acknowledged how custom sending works, and a
  recent sign-in. The sign-in is checked at the start; the callback can only
  finish a flow that started, once, for the same user.
  """

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema

  alias Tymeslot.EmailSending.{
    Access,
    Changes,
    SendingIdentityQueries,
    SendingIdentitySchema,
    Settings,
    TestMessage
  }

  alias Tymeslot.EmailSending.Microsoft.{Graph, Tokens}
  alias Tymeslot.Integrations.Shared.MicrosoftConfig
  alias Tymeslot.Integrations.Shared.OAuth.{PendingFlow, ProviderHelpers, State, TokenEndpoint}
  alias Tymeslot.Utils.UrlBuilder

  @callback_path "/auth/outlook/sending/callback"
  # Apart from the calendar's flows, so a code asked for by one cannot
  # complete the other.
  @flow :microsoft_sending
  @max_name_bytes 255

  @doc "Whether the instance offers sending through Microsoft (`Access.method_available?/1`)."
  @spec offered?() :: boolean()
  def offered?, do: Access.method_available?(:microsoft)

  @doc """
  The Microsoft page where `user` chooses an account and allows Tymeslot to
  send as it. `opts` carries the browser's `:session_token`.

  Reconnecting suggests the account already connected.
  """
  @spec start(UserSchema.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def start(user, opts) do
    with {:ok, owner} <- Access.acknowledged_owner(user),
         :ok <- Access.require_method(:microsoft),
         :ok <- Changes.require_recent_auth("updated", owner.id, opts),
         {:ok, flow} <- start_flow(owner.id) do
      {:ok, authorization_url(owner.id, flow)}
    end
  end

  @doc """
  Finishes the flow `state` belongs to: connects the account `code` was
  issued for, once a test message has gone out through it.
  """
  @spec complete(String.t(), String.t(), UserSchema.t()) ::
          {:ok, Settings.t()} | {:error, term()}
  def complete(code, state, %UserSchema{id: user_id} = user) do
    with {:ok, validated} <- State.verify(state, :microsoft, user_id),
         {:ok, verifier} <- PendingFlow.consume(validated[:nonce], user_id, @flow),
         {:ok, owner} <- Access.acknowledged_owner(user),
         :ok <- Access.require_method(:microsoft),
         settings = stored_settings(owner.id),
         {:ok, tokens} <- exchange_code(code, verifier),
         :ok <- require_granted(tokens),
         {:ok, account} <- Graph.account(tokens.access_token) do
      connect(owner, settings, account, tokens)
    end
  end

  defp connect(owner, settings, account, tokens) do
    changeset =
      SendingIdentitySchema.connection_changeset(
        settings,
        :microsoft,
        Map.merge(tokens, %{account | name: sender_name(account)})
      )

    # The candidate names the account's own address, so one that does not
    # validate is an account without a mailbox to send from.
    with {:ok, candidate} <- valid_candidate(changeset),
         token = %{method: :microsoft, access_token: tokens.access_token, fresh?: true},
         {:ok, _receipt} <- TestMessage.deliver(owner, candidate, token),
         {:ok, saved} <- save(settings, changeset) do
      {:ok, Settings.from_schema(saved)}
    end
  end

  defp valid_candidate(changeset) do
    case Changeset.apply_action(changeset, :validate) do
      {:ok, candidate} -> {:ok, candidate}
      {:error, _changeset} -> {:error, :no_mailbox}
    end
  end

  # An identity another tab saved or deleted during the test wins, whether it
  # shows as a changed revision or as the owner's one row already existing.
  defp save(settings, changeset) do
    case Changes.save_tested(settings, changeset) do
      {:error, %Changeset{}} -> {:error, :stale}
      result -> result
    end
  end

  defp stored_settings(user_id) do
    SendingIdentityQueries.get_for_user(user_id) || %SendingIdentitySchema{user_id: user_id}
  end

  defp start_flow(user_id) do
    case PendingFlow.start(user_id, @flow) do
      {:ok, flow} -> {:ok, flow}
      {:error, %Changeset{}} -> {:error, :connect_failed}
    end
  end

  defp authorization_url(user_id, flow) do
    options = [pkce: flow]

    state =
      State.generate(user_id, MicrosoftConfig.state_secret(), nil,
        nonce: PendingFlow.nonce(options)
      )

    params =
      Map.merge(
        %{
          client_id: MicrosoftConfig.client_id!(),
          redirect_uri: redirect_uri(),
          response_type: "code",
          scope: MicrosoftConfig.sending_scope(),
          state: state,
          response_mode: "query",
          prompt: "select_account"
        },
        PendingFlow.challenge_params(options)
      )

    ProviderHelpers.build_authorization_url(
      MicrosoftConfig.authorize_url(),
      params,
      stored_settings(user_id).provider_account_email
    )
  end

  defp exchange_code(code, verifier) do
    with {:ok, client_id} <- MicrosoftConfig.fetch_client_id(),
         {:ok, client_secret} <- MicrosoftConfig.fetch_client_secret(),
         body =
           PendingFlow.verifier_param([code_verifier: verifier], %{
             code: code,
             client_id: client_id,
             client_secret: client_secret,
             redirect_uri: redirect_uri(),
             grant_type: "authorization_code",
             scope: MicrosoftConfig.sending_scope()
           }),
         {:ok, tokens} <-
           TokenEndpoint.exchange_code(MicrosoftConfig.token_url(), body,
             http_options: Tokens.http_options(),
             log_context: [provider: :outlook]
           ) do
      {:ok, tokens}
    else
      {:error, _reason} -> {:error, :connect_failed}
    end
  end

  # Microsoft lets a user, or their organisation, grant less than was asked
  # for. Without a refresh token the connection would end within the hour.
  defp require_granted(%{refresh_token: refresh_token, scope: scope}) do
    if is_binary(refresh_token) and refresh_token != "" and send_granted?(scope),
      do: :ok,
      else: {:error, :permission_not_granted}
  end

  # A granted scope comes back with or without the Graph address before it.
  defp send_granted?(scope) when is_binary(scope) do
    scope
    |> String.split()
    |> Enum.any?(&(&1 |> String.split("/") |> List.last() |> String.downcase() == "mail.send"))
  end

  defp send_granted?(_scope), do: false

  # The name is the account's own. It may hold anything the directory allows,
  # so it is brought within what a From header takes.
  defp sender_name(%{name: name, email: email}) do
    cleaned =
      (name || "")
      |> String.replace(~r/[\x00-\x1F\x7F]/u, " ")
      |> String.byte_slice(0, @max_name_bytes)
      |> String.trim()

    if cleaned == "", do: email, else: cleaned
  end

  defp redirect_uri, do: UrlBuilder.build_url(@callback_path)
end
