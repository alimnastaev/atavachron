defmodule AtavachronWeb.ProseTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AtavachronWeb.Prose

  @code "font-mono text-xs bg-base-300 rounded px-1"

  test "paragraphs, headings, nested lists and code blocks come from the text" do
    text = """
    ## Summary
    **Cause:** `runShell` never reads `--command`.
    It always started the prompt.

    - **A: `runShell` ignores the flag.** Confirmed.
      - nested
    2. numbered
    ```go
    x := 1
    ```
    """

    assert Prose.blocks(text) == [
             {:heading, [{nil, "Summary"}]},
             {:paragraph,
              [
                {"font-semibold", "Cause:"},
                {nil, " "},
                {@code, "runShell"},
                {nil, " never reads "},
                {@code, "--command"},
                {nil, ".\nIt always started the prompt."}
              ]},
             {:list,
              [
                {0, "•",
                 [
                   {"font-semibold", "A: "},
                   {@code <> " font-semibold", "runShell"},
                   {"font-semibold", " ignores the flag."},
                   {nil, " Confirmed."}
                 ]},
                {1, "•", [{nil, "nested"}]},
                {0, "2.", [{nil, "numbered"}]}
              ]},
             {:code, "x := 1"}
           ]
  end

  test "only **bold** and `code` are read; an unpaired marker is shown as written" do
    assert Prose.inline("a ** b") == [{nil, "a "}, {nil, "**"}, {nil, " b"}]

    assert Prose.inline("`**p` and **x**") == [
             {@code, "**p"},
             {nil, " and "},
             {"font-semibold", "x"}
           ]

    assert Prose.inline("`unclosed and [x](https://e.test/a b)") ==
             [{nil, "`unclosed and [x](https://e.test/a b)"}]

    assert Prose.inline("**a** **b") == [
             {"font-semibold", "a"},
             {nil, " "},
             {nil, "**"},
             {nil, "b"}
           ]

    assert Prose.blocks("```\nunclosed") == [{:code, "unclosed"}]

    assert Prose.blocks("- a\n  more\nnext") ==
             [{:list, [{0, "•", [{nil, "a more"}]}]}, {:paragraph, [{nil, "next"}]}]
  end

  test "it renders escaped, with no links or images, and nothing without text" do
    html =
      render_component(&Prose.prose/1,
        text:
          ~s|**Fix:** `<script>alert(1)</script>`\n\n- [docs](https://evil.test/a "t") ![x](https://evil.test/x.png "t")|
      )

    assert html =~ ~r/<span class="font-semibold">Fix:<\/span>/
    assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute html =~ "<script>"
    assert html =~ "[docs](https://evil.test/a"
    refute html =~ "href"
    refute html =~ "<img"
    assert String.trim(render_component(&Prose.prose/1, text: nil)) == ""
  end
end
