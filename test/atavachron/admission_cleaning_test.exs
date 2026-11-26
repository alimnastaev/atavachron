defmodule Atavachron.AdmissionCleaningTest do
  # Named processes, so these run serially.
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Atavachron.Admission

  @admission :admission_cleaning_test

  defmodule Runner do
    @moduledoc false
    def child_spec(job), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [job]}}

    def start_link(job), do: {:ok, spawn_link(fn -> run(job) end)}

    defp run(job) do
      send(job.test, {:started, job.id, job.worker, self()})

      receive do
        :finish -> :ok
        :crash -> exit(:crash)
      end
    end
  end

  # A cleaner the test controls: it reports, then waits for the test's verdict.
  defp cleaner(test) do
    fn worker ->
      send(test, {:cleaning, worker, self()})

      receive do
        {:verdict, verdict} -> verdict
      end
    end
  end

  defp start_admission(workers) do
    test = self()

    start_supervised!(
      {Admission.Supervisor,
       sup_name: :admission_cleaning_test_sup,
       name: @admission,
       attempt_sup: :admission_cleaning_test_attempts,
       clean_sup: :admission_cleaning_test_cleanings,
       runner: Runner,
       cleaner: cleaner(test),
       clean_backoff_ms: 10,
       limit: 2,
       workers: workers,
       notify: fn event -> send(test, {:event, event}) end}
    )
  end

  defp job(id), do: %{id: id, test: self()}

  test "nothing is leased until a worker's first cleaning finishes" do
    start_admission(["w1"])
    :ok = Admission.enqueue(@admission, job("a"))
    assert_receive {:cleaning, "w1", cleaning}
    refute_receive {:started, "a", _, _}, 50

    send(cleaning, {:verdict, :ok})
    assert_receive {:started, "a", "w1", _pa}
  end

  test "a freed worker is cleaned before anyone gets it again" do
    start_admission(["w1"])
    :ok = Admission.enqueue(@admission, job("a"))
    assert_receive {:cleaning, "w1", c1}
    send(c1, {:verdict, :ok})
    assert_receive {:started, "a", "w1", pa}

    :ok = Admission.enqueue(@admission, job("b"))
    send(pa, :finish)
    assert_receive {:cleaning, "w1", c2}
    refute_receive {:started, "b", _, _}, 50

    send(c2, {:verdict, :ok})
    assert_receive {:started, "b", "w1", _pb}
  end

  test "a worker freed by a kill or by chaos is cleaned before reuse" do
    start_admission(["w1"])
    for id <- ~w(a b), do: :ok = Admission.enqueue(@admission, job(id))
    assert_receive {:cleaning, "w1", c1}
    send(c1, {:verdict, :ok})
    assert_receive {:started, "a", "w1", _pa}

    :ok = Admission.kill(@admission, "a")
    assert_receive {:cleaning, "w1", c2}
    refute_receive {:started, "b", _, _}, 50
    send(c2, {:verdict, :ok})
    assert_receive {:started, "b", "w1", _pb}

    assert {:ok, "b"} = Admission.chaos(@admission)
    assert_receive {:cleaning, "w1", c3}
    refute_receive {:started, "b", _, _}, 50
    send(c3, {:verdict, :ok})
    assert_receive {:started, "b", "w1", _pb2}
  end

  test "a cleaning that keeps failing marks the worker broken, and it's never leased" do
    start_admission(["w1"])
    :ok = Admission.enqueue(@admission, job("a"))

    for _failure <- 1..3 do
      assert_receive {:cleaning, "w1", cleaning}
      send(cleaning, {:verdict, {:error, :restore_failed}})
    end

    assert_receive {:event, {:worker, "w1", :broken}}
    refute_receive {:cleaning, "w1", _}, 100
    refute_receive {:started, "a", _, _}, 50
  end

  test "after a controller restart old cleanings die and every worker is cleaned again" do
    start_admission(["w1"])
    assert_receive {:cleaning, "w1", c1}
    ref = Process.monitor(c1)

    Process.exit(Process.whereis(@admission), :kill)
    assert_receive {:DOWN, ^ref, :process, ^c1, _reason}
    assert_receive {:cleaning, "w1", _c2}
  end

  test "a worker added later is cleaned before its first lease" do
    start_admission([])
    :ok = Admission.enqueue(@admission, job("a"))
    :ok = Admission.put_workers(@admission, ["w1"])

    assert_receive {:cleaning, "w1", cleaning}
    refute_receive {:started, "a", _, _}, 50
    send(cleaning, {:verdict, :ok})
    assert_receive {:started, "a", "w1", _pa}
  end

  test "a worker removed and added back during its cleaning is cleaned once" do
    start_admission(["w1"])
    assert_receive {:cleaning, "w1", c1}

    :ok = Admission.put_workers(@admission, [])
    :ok = Admission.put_workers(@admission, ["w1"])
    refute_receive {:cleaning, "w1", _}, 50

    :ok = Admission.enqueue(@admission, job("a"))
    refute_receive {:started, "a", _, _}, 50
    send(c1, {:verdict, :ok})
    assert_receive {:started, "a", "w1", _pa}
  end

  test "a worker removed and added back while it runs an attempt isn't cleaned under it" do
    start_admission(["w1"])
    :ok = Admission.enqueue(@admission, job("a"))
    assert_receive {:cleaning, "w1", c1}
    send(c1, {:verdict, :ok})
    assert_receive {:started, "a", "w1", pa}

    :ok = Admission.put_workers(@admission, [])
    :ok = Admission.put_workers(@admission, ["w1"])
    :ok = Admission.enqueue(@admission, job("b"))
    refute_receive {:cleaning, "w1", _}, 50
    refute_receive {:started, "b", _, _}, 50

    send(pa, :finish)
    assert_receive {:cleaning, "w1", c2}
    send(c2, {:verdict, :ok})
    assert_receive {:started, "b", "w1", _pb}
  end
end
