defmodule CredoChecks.WorkerCallBoundary do
  @moduledoc """
  Flags code outside the background workers that calls a worker for anything
  but building or queueing its job.

  A worker runs a job; the rules the job applies belong to a domain module
  the worker calls. When other code reaches into a worker for one of those
  rules (a parser, a deadline, a decision about what to release), the rule
  has two homes in all but name, and the next change to it has to know that
  a background job is also its public API.

  ## Flagged

  In files under `lib/`, a remote call or capture on a worker module whose
  function name does not start with `new`, `enqueue` or `schedule` and is not
  `reschedule`. Worker names are resolved through the file's aliases, so
  `alias Tymeslot.Workers.X` followed by `X.release(meeting)` is caught.

  A module is a worker when its last segment ends in `Worker`, or when it
  sits directly in a `Workers` namespace (`Tymeslot.Workers.X`,
  `Tymeslot.MeetingPayments.Workers.X`) and is not one of the `:helpers`.
  A module nested deeper (`Tymeslot.Workers.VideoRoom.ErrorPolicy`) is a
  worker's own helper, not a worker.

  ## Scoping decision

  - **Names, not `use Oban.Worker`.** The check sees one file at a time, so
    it cannot read the called module; it judges it by name. Modules directly
    in a `Workers` namespace that are not workers are the `:helpers` param.
  - **Worker code is out of scope as a caller.** A file that `use`s
    `Oban.Worker`, or whose module is itself a worker or sits anywhere under a
    `Workers` namespace, may call other workers and their helpers: that is
    the job machinery talking to itself.
  - **Arity is ignored.** A piped call has one argument fewer in the AST
    than at runtime.
  - **Not flagged:** Oban's own modules (`Oban.Worker.from_string/1`), type
    references (`Worker.t()` in a typespec), anything in comments or docs,
    `lib/mix/`, and test files.

  An `:allowed` param (list of filename substrings) exempts a reviewed
  exception.

  ## Examples

      # Bad: a domain module asks a worker for a rule
      VideoSyncWorker.release(meeting)

      # Good: the rule is a domain module's, and the worker only builds the job
      VideoRoomRelease.release(meeting)
      VideoSyncWorker.enqueue_release(meeting)
  """

  use Credo.Check,
    base_priority: :normal,
    category: :design,
    param_defaults: [
      allowed: [],
      helpers: [
        Tymeslot.Workers.Backoff,
        Tymeslot.Workers.Bounded,
        Tymeslot.Workers.CalendarSyncJob,
        Tymeslot.Workers.MeetingNotificationJob,
        Tymeslot.Workers.RetryHelpers,
        Tymeslot.Workers.SnoozePolicy,
        Tymeslot.Workers.SyncHealth,
        Tymeslot.Workers.SyncRequest,
        Tymeslot.Workers.TransactionalEmailDelivery
      ]
    ],
    explanations: [
      check: """
      Outside the background workers, a worker module may only be asked to
      build or queue its job (`new*`, `enqueue*`, `schedule*`, `reschedule`).
      A rule the job applies belongs to a domain module the worker calls.
      """,
      params: [
        allowed: "List of filename substrings exempt from the check.",
        helpers: "Modules directly in a `Workers` namespace that are not workers."
      ]
    ]

  alias Credo.Check.Params
  alias Credo.IssueMeta
  alias Credo.SourceFile

  @job_function_prefixes ["new", "enqueue", "schedule"]
  @job_functions [:reschedule]

  @doc false
  @impl Credo.Check
  @spec run(SourceFile.t(), keyword()) :: list()
  def run(%SourceFile{} = source_file, params) do
    if in_scope?(source_file, Params.get(params, :allowed, __MODULE__)) do
      ctx = %{
        issue_meta: IssueMeta.for(source_file, params),
        aliases: collect_aliases(source_file),
        helpers: params |> Params.get(:helpers, __MODULE__) |> Enum.map(&Module.split/1)
      }

      Credo.Code.prewalk(source_file, &traverse(&1, &2, ctx))
    else
      []
    end
  end

  defp in_scope?(source_file, allowed) do
    filename = source_file.filename

    lib_file?(filename) and not String.contains?(filename, "lib/mix/") and
      not test_file?(filename) and not Enum.any?(allowed, &String.contains?(filename, &1)) and
      not worker_file?(source_file)
  end

  defp lib_file?(filename),
    do: String.starts_with?(filename, "lib/") or String.contains?(filename, "/lib/")

  defp test_file?(filename) do
    String.contains?(filename, "/test/") or String.starts_with?(filename, "test/") or
      String.ends_with?(filename, "_test.exs")
  end

  defp worker_file?(source_file) do
    Credo.Code.prewalk(source_file, &worker_marker/2, false)
  end

  defp worker_marker({:use, _, [{:__aliases__, _, [:Oban, :Worker]} | _opts]} = ast, _acc),
    do: {ast, true}

  defp worker_marker({:defmodule, _, [{:__aliases__, _, segments} | _body]} = ast, acc) do
    worker_namespace? =
      Enum.all?(segments, &is_atom/1) and
        (:Workers in segments or ends_with?(List.last(segments), "Worker"))

    {ast, acc or worker_namespace?}
  end

  defp worker_marker(ast, acc), do: {ast, acc}

  ## Alias resolution

  # Maps each short name the file introduces to the full segments it stands
  # for: `alias A.B.C` gives `:C => [:A, :B, :C]`, and `as: D` gives `:D`.
  defp collect_aliases(source_file) do
    source_file
    |> Credo.Code.prewalk(&collect_alias/2, [])
    |> Map.new()
  end

  defp collect_alias({:alias, _, [target | opts]} = ast, acc) do
    entries =
      case {expand_targets(target), opts} do
        {[segments], [[as: {:__aliases__, _, [short]}]]} -> [{short, segments}]
        {targets, _opts} -> Enum.map(targets, &{List.last(&1), &1})
      end

    {ast, entries ++ acc}
  end

  defp collect_alias(ast, acc), do: {ast, acc}

  # The segments of each module an `alias` names: one for `alias A.B`, one per
  # entry for `alias A.{B, C.D}`. A target that is not all literal atoms
  # (`__MODULE__.X`) cannot be resolved and is dropped.
  defp expand_targets({:__aliases__, _, segments}) do
    if Enum.all?(segments, &is_atom/1), do: [segments], else: []
  end

  defp expand_targets({{:., _, [{:__aliases__, _, base}, :{}]}, _, entries}) do
    if Enum.all?(base, &is_atom/1) do
      for {:__aliases__, _, segments} <- entries,
          Enum.all?(segments, &is_atom/1),
          do: base ++ segments
    else
      []
    end
  end

  defp expand_targets(_other), do: []

  defp resolve([head | rest], aliases) do
    case Map.fetch(aliases, head) do
      {:ok, full} -> full ++ rest
      :error -> [head | rest]
    end
  end

  ## Traversal

  # A typespec names types, not functions, so it is skipped whole.
  defp traverse({:@, _, [{type_attr, _, _}]}, issues, _ctx)
       when type_attr in [:spec, :type, :typep, :opaque, :callback],
       do: {nil, issues}

  # `fun != :{}` skips the base of a multi-alias (`alias A.{B, C}`), which has
  # the same shape as a remote call.
  defp traverse({{:., _, [{:__aliases__, _, written}, fun]}, meta, args} = ast, issues, ctx)
       when is_atom(fun) and fun != :{} and is_list(args) do
    if Enum.all?(written, &is_atom/1) and not job_function?(fun) and
         worker?(resolve(written, ctx.aliases), ctx.helpers) do
      {ast,
       [issue(ctx.issue_meta, resolve(written, ctx.aliases), written, fun, meta[:line]) | issues]}
    else
      {ast, issues}
    end
  end

  defp traverse(ast, issues, _ctx), do: {ast, issues}

  defp job_function?(fun) do
    fun in @job_functions or
      String.starts_with?(Atom.to_string(fun), @job_function_prefixes)
  end

  ## Classification

  # `Oban.Worker` names the behaviour, not one of the application's workers.
  defp worker?([:Oban | _rest], _helpers), do: false

  defp worker?(segments, helpers) do
    names = Enum.map(segments, &Atom.to_string/1)

    cond do
      names in helpers -> false
      segments |> List.last() |> ends_with?("Worker") -> true
      true -> segments |> Enum.drop(-1) |> List.last() == :Workers
    end
  end

  defp ends_with?(segment, suffix), do: segment |> Atom.to_string() |> String.ends_with?(suffix)

  defp join(segments), do: Enum.map_join(segments, ".", &Atom.to_string/1)

  ## Issues

  defp issue(issue_meta, segments, written, fun, line) do
    format_issue(issue_meta,
      message:
        "`#{join(segments)}.#{fun}` asks a background worker for more than its job; " <>
          "move the rule into a domain module the worker calls.",
      line_no: line,
      trigger: "#{join(written)}.#{fun}"
    )
  end
end
