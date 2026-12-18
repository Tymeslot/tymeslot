defmodule Tymeslot.Security.RateLimiter.Integrations do
  @moduledoc false

  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Security.RateLimiter.Helpers
  alias Tymeslot.Security.Telemetry

  @connection_test_limit 20
  @connection_test_window_ms 600_000

  # The custom video provider, Jitsi, Nextcloud Talk and ICS subscriptions all
  # probe an arbitrary user-supplied host (raw URL, redirects followed), unlike
  # the other buckets which only ever reach a server the operator configured or
  # one fixed provider host. Give them the tightest budget of the bunch, over
  # the same window as everything else.
  @arbitrary_host_connection_test_limit 5

  # Discovery shares `@connection_test_window_ms` with every other bucket and
  # has its own limit.
  @discovery_limit 30

  @typedoc """
  Who a connection test is charged to.

  Always `{:user, user_id}` — the user who clicked "Test connection" or is
  setting up an integration. Never one instance-wide bucket: the actor is
  always required, a caller with no actor context is a bug at the call site,
  not a case to fall back to a shared bucket for. Scheduled background
  health probes are unmetered, so there is no "integration" actor here; see
  `Tymeslot.Integrations.Shared.ConnectionProbe`'s `:background` clause.
  """
  @type connection_scope :: {:user, pos_integer()}

  @typedoc """
  The connection-test bucket a provider draws its budget from. `:discovery`
  is calendar discovery, folded in here rather than kept as a separate
  function — it is metered exactly like a connection test (per-actor,
  same window), it just isn't tied to any one provider's own bucket.
  """
  @type connection_bucket ::
          :caldav
          | :nextcloud
          | :mirotalk
          | :whereby
          | :custom
          | :kmeet
          | :jitsi
          | :nextcloud_talk
          | :ics_url
          | :oauth
          | :discovery

  @typedoc """
  What the person did to reach a connection-test bucket, which is not the same
  question as which bucket they reached.

  One bucket meters several actions: the `:custom` bucket is drawn on by the
  "Test connection" button *and* by saving a self-hosted server's address, and
  an organiser who pressed "Add" never knowingly ran a connection test. The
  caller says which action it is, so the refusal can name the thing they did
  rather than the bucket it happened to land in.
  """
  @type connection_action :: :connection_test | :video_setup | :calendar_setup | :discovery

  @doc """
  Rate limit a provider's connection-test attempts, in the bucket it draws
  its budget from. The bucket key string and operation label for each
  bucket are resolved here, in the one place that has to know them.

  `action` names what the person did (see `t:connection_action/0`); the bucket's
  own label stays in the log line, where naming the bucket is the point.
  """
  @spec check_connection_test(connection_bucket(), connection_scope() | nil, connection_action()) ::
          :ok | {:error, :rate_limited, String.t()} | {:error, :unattributable}
  def check_connection_test(bucket, scope, action) do
    {bucket_key, label, operation} = bucket_info(bucket)

    case scope_key(scope) do
      {:ok, key} ->
        case Helpers.check_with_logging(
               "#{bucket_key}:#{key}",
               bucket_limit(bucket),
               @connection_test_window_ms,
               operation,
               key,
               action_label(action)
             ) do
          {:error, :rate_limited, _message} = refused ->
            Telemetry.rate_limit_refused(label)
            refused

          :ok ->
            :ok
        end

      :error ->
        Logger.error("Unattributable connection test",
          operation: operation,
          scope: LogFormat.reason(scope)
        )

        # Nothing downstream reads a message for this refusal — `ConnectionProbe`
        # deliberately never invents user-facing text for `:unattributable`
        # either (see its moduledoc); building that copy is the caller's job.
        {:error, :unattributable}
    end
  end

  # Plural noun phrases: they are read inside "the limit of 5 …". Each names an
  # action an organiser would recognise having performed, never the bucket.
  defp action_label(:connection_test), do: dgettext("errors", "connection tests")
  defp action_label(:video_setup), do: dgettext("errors", "video server checks")
  defp action_label(:calendar_setup), do: dgettext("errors", "calendar server checks")
  defp action_label(:discovery), do: dgettext("errors", "calendar lookups")

  # The bucket key string, the label a refusal is counted under (a fixed atom,
  # never derived from the key) and the operation the log line names.
  defp bucket_info(:caldav),
    do: {"caldav_connection", :caldav_connection, "CalDAV connection test"}

  defp bucket_info(:nextcloud),
    do: {"nextcloud_connection", :nextcloud_connection, "Nextcloud connection test"}

  defp bucket_info(:mirotalk),
    do: {"mirotalk_connection", :mirotalk_connection, "MiroTalk connection test"}

  defp bucket_info(:whereby),
    do: {"whereby_connection", :whereby_connection, "Whereby connection test"}

  defp bucket_info(:custom),
    do: {"custom_video_connection", :custom_video_connection, "Custom video connection test"}

  defp bucket_info(:kmeet), do: {"kmeet_connection", :kmeet_connection, "kMeet connection test"}
  defp bucket_info(:jitsi), do: {"jitsi_connection", :jitsi_connection, "Jitsi connection test"}

  defp bucket_info(:nextcloud_talk),
    do:
      {"nextcloud_talk_connection", :nextcloud_talk_connection, "Nextcloud Talk connection test"}

  defp bucket_info(:ics_url),
    do: {"ics_url_connection", :ics_url_connection, "Calendar subscription test"}

  defp bucket_info(:oauth), do: {"oauth_connection", :oauth_connection, "OAuth connection test"}

  defp bucket_info(:discovery),
    do: {"calendar_discovery", :calendar_discovery, "calendar discovery"}

  defp bucket_limit(:custom), do: @arbitrary_host_connection_test_limit
  defp bucket_limit(:jitsi), do: @arbitrary_host_connection_test_limit
  defp bucket_limit(:nextcloud_talk), do: @arbitrary_host_connection_test_limit
  defp bucket_limit(:ics_url), do: @arbitrary_host_connection_test_limit
  defp bucket_limit(:discovery), do: @discovery_limit
  defp bucket_limit(_bucket), do: @connection_test_limit

  defp scope_key({:user, user_id}) when is_integer(user_id) and user_id > 0,
    do: {:ok, "user:#{user_id}"}

  defp scope_key(_scope), do: :error
end
