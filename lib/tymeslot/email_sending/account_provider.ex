defmodule Tymeslot.EmailSending.AccountProvider do
  @moduledoc """
  What differs between the mail accounts a user can connect to send from:
  Google (`Tymeslot.EmailSending.Google`) and Microsoft
  (`Tymeslot.EmailSending.Microsoft`).

  Everything else is shared: connecting (`AccountConnection`), keeping the
  access token fresh (`Tokens`, `Workers.AccountKeepAliveWorker`) and the send
  pipeline (`Transport`). A method is also the name its OAuth client is
  configured under (`Tymeslot.Integrations.Shared.OAuthConfig`).
  """

  alias Swoosh.Email
  alias Tymeslot.EmailSending.MailApi
  alias Tymeslot.EmailSending.Tokens
  alias Tymeslot.Integrations.Shared.OAuth.TokenEndpoint

  @type method :: :google | :microsoft
  @type account :: %{id: String.t(), email: String.t(), name: String.t() | nil}

  @modules %{
    google: Tymeslot.EmailSending.Google,
    microsoft: Tymeslot.EmailSending.Microsoft
  }

  @doc "The provider's name, as its users know it."
  @callback name() :: String.t()

  @doc "Its `OAuthConfig` module, which also has its `authorize_url/0`."
  @callback config() :: module()

  @doc "The path its consent page sends the browser back to."
  @callback callback_path() :: String.t()

  @doc """
  What `PendingFlow` keeps its flows under: apart from the calendar's and
  video's, so that a code asked for by one cannot complete the other.
  """
  @callback flow() :: atom()

  @doc "The scope the consent page asks for: sending, and whose account it is."
  @callback sending_scope() :: String.t()

  @doc "Parameters of the consent page beyond those every provider takes."
  @callback authorize_params() :: map()

  @doc "The scope to name at the token endpoint, or nil where the grant's own applies."
  @callback token_scope() :: String.t() | nil

  @doc "How many days a refresh token lasts without being used."
  @callback refresh_token_days() :: pos_integer()

  @doc "Whether the granted `scope` allows sending."
  @callback send_granted?(scope :: String.t()) :: boolean()

  @doc "Whose account `tokens` belong to, and the address it sends from."
  @callback account(TokenEndpoint.tokens()) ::
              {:ok, account()} | {:error, :connect_failed | :no_mailbox}

  @doc "Sends `email` as the account `token` belongs to."
  @callback send_mail(Email.t(), Tokens.token()) ::
              {:ok, :accepted} | {:error, MailApi.send_error()}

  @doc "Every connectable method."
  @spec methods() :: [method(), ...]
  def methods, do: Map.keys(@modules)

  @doc "The module implementing `method`."
  @spec module(method()) :: module()
  def module(method), do: Map.fetch!(@modules, method)

  @doc "The name of `method`'s provider, to put in a sentence."
  @spec name(method()) :: String.t()
  def name(method), do: module(method).name()
end
