defmodule Atavachron.AdmissionWorkersTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Atavachron.Admission

  @admission :admission_workers_test

  defmodule Runner do
    @moduledoc false
    # A stand-in attempt that also reports which worker it was given.
    def child_spec(job), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [job]}}

    def start_link(job), do: {:ok, spawn_link(fn -> run(job) end)}

    defp run(job) do
      send(job.test, {:started, job.id, job.try, job.worker, self()})

      receive do
        :finish -> :ok
        :crash -> exit(:crash)
      end
    end
  end

  defp start_admission(workers) do
    test = self()

    start_supervised!(
      {Admission.Supervisor,
       sup_name: :admission_workers_test_sup,
       name: @admission,
       attempt_sup: :admission_workers_test_attempts,
       runner: Runner,
       cleaner: fn _worker -> :ok end,
       limit: 2,
       workers: workers,
       notify: fn event -> send(test, {:event, event}) end}
    )
  end

  defp job(id), do: %{id: id, test: self()}

  test "two attempts never share a worker, whatever the limit" do
    start_admission(["w1"])
    for id <- ~w(a b), do: :ok = Admission.enqueue(@admission, job(id))

    assert_receive {:started, "a", 1, "w1", pa}
    refute_receive {:started, "b", _, _, _}, 50

    send(pa, :finish)
    assert_receive {:started, "b", 1, "w1", _pb}
  end

  test "a crashed attempt frees its worker for the retry" do
    start_admission(["w1", "w2"])
    for id <- ~w(a b), do: :ok = Admission.enqueue(@admission, job(id))
    assert_receive {:started, "a", 1, "w1", pa}
    assert_receive {:started, "b", 1, "w2", _pb}

    send(pa, :crash)
    assert_receive {:started, "a", 2, "w1", _pa2}
  end

  test "a newly added worker is used at once" do
    start_admission([])
    :ok = Admission.enqueue(@admission, job("a"))
    refute_receive {:started, "a", _, _, _}, 50

    :ok = Admission.put_workers(@admission, ["w1"])
    assert_receive {:started, "a", 1, "w1", _pa}
  end
end
