defmodule Tymeslot.Integrations.Calendar.CredentialFields do
  @moduledoc """
  Field-level validation and sanitisation of CalDAV credential input.

  One function per field a user types when connecting a calendar server: the
  URL, the username, the password, and the calendar paths. Each sanitises its
  input and returns either the cleaned value or a `%{field => message}` error
  ready to render against that field.

  Every field here is an identifier or a credential handed to the calendar
  server, so each is sanitised in `:plain_text` mode (null bytes, Unicode
  normalisation, trimming) and then accepted or rejected, never rewritten.
  `:strict` mode would percent-decode the value and strip `0x<hex>` runs and
  everything from `--` onwards, quietly turning `crypto0xabc@corp.com` into
  `crypto@corp.com`: a different mailbox, possibly someone else's.

  These are shared by the two surfaces that collect the same credentials — the
  integration form and the discovery/test-connection probe — so that a rule
  tightened for one automatically holds for the other. `validate_calendar_url/1`
  is the one that matters most: it blocks loopback, link-local and RFC 1918
  addresses, which is what stops an authenticated user using the connect form to
  probe the server's own network. That block is lifted only by the operator's
  explicit `ALLOW_PRIVATE_IPS_FOR_CALENDAR` opt-out, read through
  `Tymeslot.Security.SsrfGuard.allow_private_for_calendar?/0` so this surface, the changeset
  and the request-time guard cannot drift apart.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Shared.InputValidators
  alias Tymeslot.Security.SsrfGuard
  alias Tymeslot.Security.UniversalSanitizer
  alias Tymeslot.Security.UrlValidation

  @doc """
  Validates the mailbox address an EWS availability read is addressed to.

  Deliberately **not** validated through
  `Tymeslot.Security.FieldValidators.EmailValidator`, which checks the domain
  ending against the public TLD list. This is not an address we ever send mail
  to: it is an identifier handed to an Exchange server the account owner has
  already authenticated against, and an on-premises deployment routinely
  addresses mailboxes in an internal-only domain (`.local`, `.corp`,
  `.internal`) that is not, and never will be, a public TLD. Rejecting those
  would refuse exactly the deployments this provider exists for, for the same
  reason `validate_calendar_url/1` carries the `ALLOW_PRIVATE_IPS_FOR_CALENDAR`
  opt-out. What is checked is the shape the operation needs: one `@`, with a
  non-empty local part and a dotless-or-dotted host, and no whitespace.
  """
  @spec mailbox(term(), map()) :: {:ok, String.t()} | {:error, map()}
  def mailbox(value, metadata), do: validate_mailbox(value, metadata)

  @doc """
  Validates a CalDAV server URL. Optional: a blank URL is accepted.

  `saved:` is the address of the integration being reconnected, if any; a
  URL on its host and port passes the port rule
  (`Tymeslot.Security.SsrfGuard.validate_port/2`).
  """
  @spec server_url(term(), map(), keyword()) :: {:ok, String.t()} | {:error, map()}
  def server_url(value, metadata, opts \\ []), do: validate_server_url(value, metadata, opts)

  @doc "Validates a required username."
  @spec username(term(), map()) :: {:ok, String.t()} | {:error, map()}
  def username(value, metadata), do: validate_username(value, metadata)

  @doc "Validates a required password."
  @spec password(term(), map()) :: {:ok, String.t()} | {:error, map()}
  def password(value, metadata), do: validate_password(value, metadata)

  @doc "Validates the optional calendar-path list, accepting `\"*\"` for auto-discovery."
  @spec calendar_paths(term(), map()) :: {:ok, String.t()} | {:error, map()}
  def calendar_paths(value, metadata), do: validate_calendar_paths(value, metadata)

  @doc """
  Validates a calendar server URL, rejecting internal network addresses.

  Mirrors the persistence posture in `CalendarIntegrationSchema`, which
  validates `:base_url` with `block_private_ips: true`. Discovery,
  test-connection and feed-subscription forms must all reject internal hosts
  (loopback, link-local, RFC 1918) so an authenticated user cannot probe them
  server-side any more than they can save such a URL on an integration.
  It also refuses a port web servers do not listen on
  (`Tymeslot.Security.SsrfGuard.validate_port/2`).
  """
  @spec validate_calendar_url(term()) :: :ok | {:error, String.t()}
  def validate_calendar_url(url), do: do_validate_calendar_url(url, [])

  @doc """
  Redacts a URL down to scheme and host for logging.
  """
  @spec sanitize_url_for_logging(term()) :: String.t()
  def sanitize_url_for_logging(url), do: do_sanitize_url_for_logging(url)

  # Optional for some providers
  defp validate_server_url(nil, _metadata, _opts), do: {:ok, ""}
  defp validate_server_url("", _metadata, _opts), do: {:ok, ""}

  # The private-address opt-out also admits a single-label host (a Docker
  # service name), which the shape check would otherwise refuse before
  # `do_validate_calendar_url/1` could apply the same opt-out to the https rule.
  defp validate_server_url(url, metadata, opts) when is_binary(url) do
    case InputValidators.validate_server_url(url, metadata,
           error_message:
             dgettext(
               "integrations_calendar",
               "Please enter a valid server URL (e.g., https://cloud.example.com)"
             ),
           internal_names_local: SsrfGuard.allow_private_for_calendar?(),
           validate_url_fn: &do_validate_calendar_url(&1, opts)
         ) do
      {:ok, sanitized_url} -> {:ok, sanitized_url}
      {:error, error} -> {:error, %{url: error}}
    end
  end

  defp validate_server_url(_value, _metadata, _opts) do
    {:error, %{url: dgettext("integrations_calendar", "Server URL must be text")}}
  end

  defp validate_username(nil, _metadata), do: {:error, %{username: username_required_message()}}
  defp validate_username("", _metadata), do: {:error, %{username: username_required_message()}}

  defp validate_username(username, metadata) when is_binary(username) do
    case UniversalSanitizer.sanitize_and_validate(username, mode: :plain_text, metadata: metadata) do
      {:ok, sanitized_username} ->
        cond do
          String.length(sanitized_username) > 255 ->
            {:error,
             %{
               username:
                 dgettext(
                   "integrations_calendar",
                   "Username must be 255 characters or less"
                 )
             }}

          String.length(String.trim(sanitized_username)) < 1 ->
            {:error, %{username: username_required_message()}}

          true ->
            {:ok, String.trim(sanitized_username)}
        end

      {:error, error} ->
        {:error, %{username: error}}
    end
  end

  defp validate_username(_value, _metadata) do
    {:error, %{username: dgettext("integrations_calendar", "Username must be text")}}
  end

  defp validate_mailbox(nil, _metadata), do: {:error, %{mailbox: mailbox_required_message()}}
  defp validate_mailbox("", _metadata), do: {:error, %{mailbox: mailbox_required_message()}}

  defp validate_mailbox(mailbox, metadata) when is_binary(mailbox) do
    case UniversalSanitizer.sanitize_and_validate(mailbox, mode: :plain_text, metadata: metadata) do
      {:ok, sanitized} ->
        trimmed = String.trim(sanitized)

        cond do
          trimmed == "" -> {:error, %{mailbox: mailbox_required_message()}}
          String.length(trimmed) > 255 -> {:error, %{mailbox: mailbox_too_long_message()}}
          not mailbox_shaped?(trimmed) -> {:error, %{mailbox: mailbox_invalid_message()}}
          true -> {:ok, trimmed}
        end

      {:error, error} ->
        {:error, %{mailbox: error}}
    end
  end

  defp validate_mailbox(_value, _metadata) do
    {:error, %{mailbox: mailbox_invalid_message()}}
  end

  # One `@`, something either side of it, and no whitespace anywhere. Anchored
  # so a value merely *containing* an address cannot pass.
  defp mailbox_shaped?(value) do
    Regex.match?(~r/\A[^\s@]+@[^\s@]+\z/u, value)
  end

  defp mailbox_required_message do
    dgettext(
      "integrations_calendar",
      "Enter the mailbox address to check availability for"
    )
  end

  defp mailbox_too_long_message do
    dgettext("integrations_calendar", "Mailbox address must be 255 characters or less")
  end

  defp mailbox_invalid_message do
    dgettext(
      "integrations_calendar",
      "Enter a mailbox address in the form name@example.com"
    )
  end

  defp validate_password(nil, _metadata), do: {:error, %{password: password_required_message()}}
  defp validate_password("", _metadata), do: {:error, %{password: password_required_message()}}

  defp validate_password(password, _metadata) when is_binary(password) do
    cond do
      not String.valid?(password) ->
        {:error, %{password: password_invalid_characters_message()}}

      String.contains?(password, "\x00") ->
        {:error, %{password: password_invalid_characters_message()}}

      String.length(password) > 500 ->
        {:error,
         %{
           password: dgettext("integrations_calendar", "Password must be 500 characters or less")
         }}

      String.length(String.trim(password)) < 1 ->
        {:error, %{password: password_required_message()}}

      true ->
        {:ok, password}
    end
  end

  defp validate_password(_value, _metadata) do
    {:error, %{password: dgettext("integrations_calendar", "Password must be text")}}
  end

  defp validate_calendar_paths(nil, _metadata), do: {:ok, ""}
  defp validate_calendar_paths("", _metadata), do: {:ok, ""}
  # Auto-discovery
  defp validate_calendar_paths("*", _metadata), do: {:ok, "*"}

  # Handle arrays by converting to comma-separated string
  defp validate_calendar_paths(calendar_paths, metadata) when is_list(calendar_paths) do
    validate_calendar_paths(Enum.join(calendar_paths, ","), metadata)
  end

  defp validate_calendar_paths(calendar_paths, metadata) when is_binary(calendar_paths) do
    case UniversalSanitizer.sanitize_and_validate(calendar_paths,
           mode: :plain_text,
           metadata: metadata
         ) do
      {:ok, sanitized_paths} ->
        case validate_calendar_paths_format(sanitized_paths) do
          :ok -> {:ok, sanitized_paths}
          {:error, error} -> {:error, %{calendar_paths: error}}
        end

      {:error, error} ->
        {:error, %{calendar_paths: error}}
    end
  end

  defp validate_calendar_paths(_value, _metadata) do
    {:error, %{calendar_paths: dgettext("integrations_calendar", "Calendar paths must be text")}}
  end

  defp validate_calendar_paths_format(paths) do
    if String.length(paths) > 5000 do
      {:error,
       dgettext("integrations_calendar", "Calendar paths must be 5000 characters or less")}
    else
      # Split by newlines OR commas and validate each path/URL
      separators = if String.contains?(paths, ","), do: [","], else: ["\n", "\r\n"]

      paths
      |> String.split(separators, trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> validate_individual_paths()
    end
  end

  defp validate_individual_paths([]), do: :ok

  defp validate_individual_paths(paths) do
    invalid_paths = Enum.filter(paths, &invalid_path?/1)

    if Enum.empty?(invalid_paths) do
      :ok
    else
      {:error,
       dgettext(
         "integrations_calendar",
         "Some calendar paths have invalid format. Use full URLs (https://...) or paths (/calendar/)"
       )}
    end
  end

  defp invalid_path?(path) do
    cond do
      String.starts_with?(path, ["http://", "https://"]) ->
        case do_validate_calendar_url(path, []) do
          :ok -> false
          _error -> true
        end

      String.starts_with?(path, "/") ->
        false

      true ->
        true
    end
  end

  # Mirrors the persistence posture in `CalendarIntegrationSchema`, which
  # validates `:base_url` against the same opt-out. Discovery/test-connection
  # forms must reject internal hosts (loopback, link-local, RFC 1918) so an
  # authenticated user can't probe them server-side any more than they can save
  # such a URL on the integration.
  #
  # The block lifts only when the operator sets
  # `ALLOW_PRIVATE_IPS_FOR_CALENDAR=true`, the same switch the request-time
  # guard honours. Reading it here is what makes that switch usable at all: a
  # URL the guard would permit still has to survive this form and the changeset
  # before it can be saved.
  #
  # The same opt-out lets plain http reach a server on an internal name (a
  # Docker service name, `.lan`, `.home.arpa`), which never leaves the network.
  #
  # Every caller is a form taking an address for a new connection or a
  # discovery, so the port rule applies here and the probe never reaches a
  # port it refuses; `opts[:saved]` is the address a reconnect replaces.
  defp do_validate_calendar_url(url, opts) do
    allow_private = SsrfGuard.allow_private_for_calendar?()

    with :ok <-
           UrlValidation.validate_http_url(url,
             enforce_https_for_public: true,
             internal_names_local: allow_private,
             block_private_ips: not allow_private,
             https_error_message:
               dgettext("integrations_calendar", "Use HTTPS for non-local calendar servers"),
             private_ip_error_message:
               dgettext(
                 "integrations_calendar",
                 "Private or local network addresses are not allowed"
               )
           ) do
      SsrfGuard.validate_port(url, allow_private: allow_private, saved: opts[:saved])
    end
  end

  defp username_required_message,
    do: dgettext("integrations_calendar", "Username is required")

  defp password_required_message,
    do: dgettext("integrations_calendar", "Password is required")

  defp password_invalid_characters_message,
    do: dgettext("integrations_calendar", "Password contains invalid characters")

  # Strips any userinfo so credentials embedded in a URL never reach the logs.
  defp do_sanitize_url_for_logging(url) do
    uri = URI.parse(url)
    URI.to_string(%{uri | userinfo: nil})
  end
end
