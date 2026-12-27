defmodule Tymeslot.Auth.OAuth.SignupConfirmation do
  @moduledoc """
  Social sign-up with an address the user typed, finished only once they
  prove they own it.

  When the provider vouches for no email, the complete-registration form asks
  for one. Creating the account there and then (unverified) would make the
  address's fate visible: a free address gains an account linked to the
  identity, so the next sign-in with that identity lands somewhere different
  from a taken address's. So no account is created at the form. Instead the
  typed address is emailed a link carrying a signed, expiring token holding
  everything the account needs; following it creates the account, already
  verified, and signs the owner in. A taken address is sent the sign-up
  attempt notice instead. The form's reply is identical either way, and until
  the link is followed the identity stays unlinked in both cases.

  The link proves the mailbox, not the identity the account will be opened
  with: whoever filled in the form may have typed someone else's address. The
  account is therefore created only for a reader who also holds that identity:
  one in the browser that signed in with it to reach the form
  (`Tymeslot.Auth.SignupBrowser`), or one who signs in with it again. Anybody
  else would be handed an account that the form's sender can sign in to.

  The token is signed, not encrypted, so it carries nothing that is not also
  in the email it travels in. It is kept out of the session and, like every
  emailed link, stored encrypted in the job's args.
  """

  require Logger

  alias Tymeslot.Auth.OAuth.{Providers, UserRegistration}
  alias Tymeslot.Auth.RateLimit
  alias Tymeslot.Auth.SignupBrowser
  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Repo
  alias Tymeslot.Security.{RateLimiter, SecurityLogger}
  alias Tymeslot.SignedToken
  alias Tymeslot.Utils.UrlBuilder

  @type provider :: Providers.provider()

  @typedoc """
  What shows the reader holds the sign-up's identity: the id of the browser
  they are in, or the identity they have just signed in with.
  """
  @type holder :: {:browser, SignupBrowser.id() | nil} | {:identity, provider(), String.t()}

  @doc """
  Emails `oauth_data.email` the link that finishes this sign-up.

  Spends the requesting address's verification allowance first, exactly as a
  sign-up with a taken address does (`Registration.answer_taken_address/2`),
  and reports the same `:sent` or `:rate_limited`. Over the recipient's own
  cap nothing is sent, and the reply does not change.

  `opts` carries the client's `:ip` and the id of its `:browser`, where the
  link will finish the sign-up without signing in again.
  """
  @spec request(provider(), map(), map(), keyword()) :: :sent | :rate_limited
  def request(provider, oauth_data, profile_params, opts) do
    ip = opts[:ip]
    limit = RateLimiter.check(:verification_ip, ip)

    case RateLimit.check(limit, event: "email_verification", identifier: nil, ip: ip) do
      :ok ->
        send_link(provider, oauth_data, profile_params, opts[:browser])
        :sent

      {:error, :rate_limited, _message} ->
        :rate_limited
    end
  end

  defp send_link(provider, oauth_data, profile_params, browser) do
    email = oauth_data.email

    with :ok <- RateLimiter.check(:social_signup_confirmation, email),
         {:ok, _status} <-
           EmailScheduler.schedule_social_signup_confirmation(%{
             email: email,
             name: oauth_data[:name],
             provider: to_string(provider),
             confirm_url:
               UrlBuilder.oauth_signup_confirmation_url(
                 sign(provider, oauth_data, profile_params, browser)
               ),
             locale: Gettext.get_locale(TymeslotWeb.Gettext)
           }) do
      :ok
    else
      {:error, :rate_limited, _message} ->
        SecurityLogger.log_rate_limit_violation(email, "social_signup_confirmation", %{})

      {:error, reason} ->
        Logger.error("Failed to schedule sign-up confirmation", reason: LogFormat.reason(reason))
    end
  end

  defp sign(provider, oauth_data, profile_params, browser) do
    SignedToken.sign(:oauth_signup_confirmation, %{
      "provider" => to_string(provider),
      "provider_uid" => oauth_data.provider_uid,
      "email" => oauth_data.email,
      "name" => oauth_data[:name],
      "terms_accepted" => oauth_data[:terms_accepted] == true,
      "terms_accepted_at" => oauth_data[:terms_accepted_at],
      "full_name" => profile_params[:full_name],
      "detected_locale" => oauth_data[:detected_locale],
      "browser" => SignupBrowser.fingerprint(browser)
    })
  end

  @doc """
  What the reader of the link must do to finish the sign-up `token`
  describes: `:confirm` in the browser it was started in, or `:sign_in` with
  the provider again anywhere else. Creates nothing.
  """
  @spec next_step(String.t(), SignupBrowser.id() | nil) ::
          {:ok, provider(), :confirm | :sign_in} | {:error, :invalid_link}
  def next_step(token, browser) do
    with {:ok, provider, claims} <- open(token),
         :ok <- still_possible(provider, claims) do
      step = if held_by?({:browser, browser}, provider, claims), do: :confirm, else: :sign_in
      {:ok, provider, step}
    else
      reason -> refuse(reason)
    end
  end

  @doc """
  Finishes the sign-up `token` describes for the `holder` of its identity:
  creates the account, verified, and returns it for signing in.

  A holder that is not the identity's is `{:error, :not_holder}`, and creates
  nothing. Any other reason not to (expired, tampered, the identity already
  linked, the address taken since, sign-ups or the provider switched off) is
  the one `{:error, :invalid_link}`: the visitor is sent to sign in either
  way, and the reason is logged, not shown.
  """
  @spec confirm(String.t(), holder(), map()) ::
          {:ok, provider(), map()} | {:error, :invalid_link | :not_holder}
  def confirm(token, holder, metadata) do
    with {:ok, provider, claims} <- open(token),
         {:holder, true} <- {:holder, held_by?(holder, provider, claims)},
         :ok <- still_possible(provider, claims),
         {:ok, user} <- create(provider, claims, metadata) do
      {:ok, provider, user}
    else
      {:holder, false} -> {:error, :not_holder}
      reason -> refuse(reason)
    end
  end

  defp refuse(reason) do
    Logger.info("Sign-up confirmation link refused", reason: LogFormat.reason(reason))
    {:error, :invalid_link}
  end

  defp open(token) do
    with {:ok, claims} <- SignedToken.verify(:oauth_signup_confirmation, token),
         {:ok, provider} <- Providers.parse(claims["provider"]) do
      {:ok, provider, claims}
    end
  end

  defp held_by?({:browser, id}, _provider, claims), do: SignupBrowser.same?(claims["browser"], id)

  defp held_by?({:identity, provider, uid}, provider, claims) when is_binary(uid),
    do: uid == claims["provider_uid"]

  defp held_by?({:identity, _provider, _uid}, _other_provider, _claims), do: false

  defp still_possible(provider, claims) do
    cond do
      not Config.registration_enabled?() ->
        :registration_disabled

      not Providers.enabled?(provider) ->
        :provider_disabled

      Providers.find_user(provider, claims["provider_uid"], Repo) != {:error, :not_found} ->
        :identity_linked

      match?({:ok, _user}, UserQueries.get_user_by_email(claims["email"])) ->
        :email_taken

      true ->
        :ok
    end
  end

  # The address is proved by the link and the identity by its holder, so the
  # account is created exactly as one whose email the provider vouched for:
  # verified.
  defp create(provider, claims, metadata) do
    oauth_data = %{
      provider: claims["provider"],
      provider_uid: claims["provider_uid"],
      email: claims["email"],
      email_from_provider: true,
      name: claims["name"] || "",
      terms_accepted: claims["terms_accepted"],
      detected_locale: claims["detected_locale"]
    }

    # The terms were accepted at the form, which can be a day before the link is
    # followed. A link that does not say when leaves the time nil.
    accepted = %{
      terms_accepted: claims["terms_accepted"],
      terms_accepted_at: claims["terms_accepted_at"]
    }

    case UserRegistration.create_oauth_user(
           provider,
           oauth_data,
           %{full_name: claims["full_name"]},
           metadata: Map.merge(metadata, accepted)
         ) do
      {:ok, %{verified_at: %DateTime{}} = user} -> {:ok, user}
      other -> {:not_created, other}
    end
  end
end
