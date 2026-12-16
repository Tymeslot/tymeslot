defmodule Tymeslot.Jobs.WorkerNameLiteralsTest do
  @moduledoc "See `Tymeslot.Test.WorkerNameLiterals`."
  use ExUnit.Case, async: true

  @moduletag :workers
  @moduletag :unit

  alias Tymeslot.Test.WorkerNameLiterals

  test "no Oban worker's name is written out as a string in lib/" do
    assert WorkerNameLiterals.quoted("lib") == []
  end

  @tag :tmp_dir
  test "finds a worker's name quoted, plain or as an Elixir atom string", %{tmp_dir: dir} do
    File.mkdir!(Path.join(dir, "nested"))

    File.write!(
      Path.join(dir, "nested/plain.ex"),
      ~s(where: j.worker == "Tymeslot.Workers.EmailWorker")
    )

    File.write!(
      Path.join(dir, "atom.ex"),
      ~s|String.to_atom("Elixir.Tymeslot.Workers.EmailWorker")|
    )

    File.write!(Path.join(dir, "longer.ex"), ~s("Tymeslot.Workers.EmailWorkerSupervisor"))
    File.write!(Path.join(dir, "not_a_worker.ex"), ~s("Tymeslot.Security.Encryption"))

    File.write!(
      Path.join(dir, "module.ex"),
      "Oban.Worker.to_string(Tymeslot.Workers.EmailWorker)"
    )

    assert dir
           |> WorkerNameLiterals.quoted()
           |> Enum.map(fn {file, name} -> {Path.relative_to(file, dir), name} end)
           |> Enum.sort() == [
             {"atom.ex", "Tymeslot.Workers.EmailWorker"},
             {"nested/plain.ex", "Tymeslot.Workers.EmailWorker"}
           ]
  end
end
