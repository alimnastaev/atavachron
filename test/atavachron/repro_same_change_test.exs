defmodule Atavachron.ReproSameChangeTest do
  use ExUnit.Case, async: true

  alias Atavachron.Repro

  # Run 15, Nov 29: R on worker-a and V on worker-b printed the same change with
  # blob hashes shortened to different lengths, and the gate called it a change.
  @r_diff """
  diff --git a/internal/appconfig/validation_test.go b/internal/appconfig/validation_test.go
  index c262fab..81ffc27 100644
  --- a/internal/appconfig/validation_test.go
  +++ b/internal/appconfig/validation_test.go
  @@ -158,3 +158,5 @@ func TestCacheDiskValidation(t *testing.T) {
   \t_, err = cfg.ToMachineConfig("app", nil)
   \trequire.NoError(t, err)
   }
  +
  +func TestServiceWithoutPorts(t *testing.T) {}
  """

  defp with_index(index), do: String.replace(@r_diff, "index c262fab..81ffc27 100644", index)

  test "the same change with hashes shortened to different lengths is the same change" do
    v_diff = with_index("index c262fab9f..81ffc2745 100644")

    assert Repro.same_change?(@r_diff, v_diff)
    assert Repro.same_change?(v_diff, @r_diff)
    assert Repro.same_change?(@r_diff, with_index("index c262fab9f2b1..81ffc2745ab0 100644"))
  end

  test "a different hash, mode or line is a different change" do
    refute Repro.same_change?(@r_diff, with_index("index c262fab..91ffc27 100644"))
    refute Repro.same_change?(@r_diff, with_index("index c262fab..81ffc27 100755"))
    refute Repro.same_change?(@r_diff, String.replace(@r_diff, "{}", "{ t.Fail() }"))
  end

  test "an extra file in V's diff is a different change" do
    extra = """
    diff --git a/internal/appconfig/flyctl.config.lock b/internal/appconfig/flyctl.config.lock
    index e69de29..d00491f 100644
    --- a/internal/appconfig/flyctl.config.lock
    +++ b/internal/appconfig/flyctl.config.lock
    @@ -0,0 +1 @@
    +1
    """

    refute Repro.same_change?(@r_diff, @r_diff <> extra)
  end

  test "a missing diff is never the same change" do
    refute Repro.same_change?(nil, @r_diff)
    refute Repro.same_change?(@r_diff, nil)
  end
end
