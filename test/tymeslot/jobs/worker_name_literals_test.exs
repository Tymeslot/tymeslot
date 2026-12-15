defmodule Tymeslot.Jobs.WorkerNameLiteralsTest do
  @moduledoc "See `Tymeslot.Test.WorkerNameLiterals`."
  use ExUnit.Case, async: true

  @moduletag :workers
  @moduletag :unit

  alias Tymeslot.Test.WorkerNameLiterals

  test "no Oban worker's name is written out as a string in lib/" do
    names = WorkerNameLiterals.worker_names([:tymeslot])
    assert "Tymeslot.Workers.EmailWorker" in names

    assert WorkerNameLiterals.quoted("lib/**/*.{ex,exs}", names) == []
  end

  @tag :tmp_dir
  test "finds a worker's name quoted, plain or as an Elixir atom string", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "plain.ex"), ~s(where: j.worker == "Tymeslot.Workers.EmailWorker"))

    File.write!(
      Path.join(dir, "atom.ex"),
      ~s|String.to_atom("Elixir.Tymeslot.Workers.EmailWorker")|
    )

    File.write!(Path.join(dir, "longer.ex"), ~s("Tymeslot.Workers.EmailWorkerSupervisor"))

    File.write!(
      Path.join(dir, "module.ex"),
      "Oban.Worker.to_string(Tymeslot.Workers.EmailWorker)"
    )

    assert dir
           |> Path.join("*.ex")
           |> WorkerNameLiterals.quoted(["Tymeslot.Workers.EmailWorker"])
           |> Enum.map(fn {file, name} -> {Path.basename(file), name} end)
           |> Enum.sort() == [
             {"atom.ex", "Tymeslot.Workers.EmailWorker"},
             {"plain.ex", "Tymeslot.Workers.EmailWorker"}
           ]
  end
end
