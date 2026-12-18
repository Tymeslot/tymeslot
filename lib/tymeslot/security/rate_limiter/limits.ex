defmodule Tymeslot.Security.RateLimiter.Limits do
  @moduledoc """
  Every named rate limit, in one table made of the areas that define them
  (`Tymeslot.Security.RateLimiter.Limits.Area`): `Accounts`, `Booking`,
  `Endpoints` and `Dashboard`.

  Each entry says how its bucket key is built, what it allows, and how a
  refusal is labelled:

  - `:prefix`: the start of the bucket key. Keys are `"<prefix>:<key>"` and
    must stay byte-identical across releases, since live counters are keyed on
    them; `RateLimiterKeysTest` pins every one.
  - `:scope`: what the caller's key is, and so how it becomes the last part of
    the bucket key.
    - `:source`: a client address, keyed by `RateLimiter.source_key/1` (IPv6
      by its /64).
    - `:user`: a user id, which must be a positive integer; anything else is
      refused as `{:error, :invalid_user_id}` rather than collapsed into one
      shared bucket.
    - `:id`: another record's id (an integration), refused as
      `{:error, :invalid_id}` on the same terms.
    - `:email`: an address, trimmed and downcased so its variants share one
      bucket.
    - `:key`: a string the caller has already built (an id, a hash, an actor).
  - Either `:limit` and `:window_ms` for one window, or `:tiers`, a list of
    `{label, limit, window_ms}` ordered shortest window first, each charged as
    `"<bucket>:<label>"`. No window runs past a day: the limiter keeps its hits
    in node-local ETS, which every deploy clears, so a longer one promised a
    policy nobody enforced while holding one row per hit for its whole span.
    `:tiers` may instead be `{module, function, args}`, called as the entry
    is read, for tiers that runtime config sizes.
  - `:operation`: the English bucket name the log line carries.
  - `:action`: optional, the localised plural the refusal says out loud
    ("the limit of 5 signup attempts"), stored as a msgid.
  - `:log`: `false` where a refusal writes no log line here: the flood caps
    on machine-to-machine endpoints, whose refusals would otherwise write one
    warning per request under a flood; limits whose refusal has never been
    logged (form keystrokes, public poll voting, settings edits); reads of
    a booking page's times, refused once per click of a script; the
    auth limits, whose refusals the auth flows log once as a
    `rate_limit_violation` security event (`Tymeslot.Auth.RateLimit`);
    the per-host booking cap and the LiveView socket's caps, whose refusals
    the booking guard and `TymeslotWeb.LiveSocket` log as security events;
    the per-host cap on abuse reports, whose refusals raise an admin alert; and
    the scanner probe limit, which exists to keep a scan to one log line.
  - `:ban_evidence`: `false` on a `:source`-scoped limit whose refusal is no
    evidence against the source (`Tymeslot.Security.Ban`): the caps on
    endpoints that providers and calendar clients call from shared
    addresses, the limits that only throttle a log line, analytics, and
    the LiveView socket connects every open page repeats after a deploy.
  """

  alias Tymeslot.Security.RateLimiter.Limits.Accounts
  alias Tymeslot.Security.RateLimiter.Limits.Area
  alias Tymeslot.Security.RateLimiter.Limits.Booking
  alias Tymeslot.Security.RateLimiter.Limits.Dashboard
  alias Tymeslot.Security.RateLimiter.Limits.Endpoints

  @type scope :: :source | :user | :id | :email | :key
  @type tier :: {String.t(), pos_integer(), pos_integer()}
  @type t :: keyword()
  @type name :: atom()

  # Every area of the table, read at runtime so that a change to one area
  # recompiles nothing else. An area left off this list is not an error: its
  # limits are simply absent, which `RateLimiterKeysTest` catches, as it does
  # a name two areas define.
  @areas [Accounts, Booking, Endpoints, Dashboard]

  @doc "The entry for `name`; raises on a name that is not in the table."
  @spec fetch!(name()) :: t()
  def fetch!(name) do
    case Enum.find_value(@areas, &Map.get(&1.limits(), name)) do
      nil -> raise KeyError, key: name, term: __MODULE__
      entry -> resolve(entry)
    end
  end

  @doc "Every entry, by name. Raises on a name defined in two areas."
  @spec all() :: %{name() => t()}
  def all do
    @areas
    |> Enum.map(& &1.limits())
    |> Area.merge_disjoint()
    |> Map.new(fn {name, entry} -> {name, resolve(entry)} end)
  end

  defp resolve(entry) do
    case Keyword.fetch(entry, :tiers) do
      {:ok, {module, function, args}} -> Keyword.put(entry, :tiers, apply(module, function, args))
      _fixed -> entry
    end
  end
end
