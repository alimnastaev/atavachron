defmodule AtavachronWeb.CodeView do
  @moduledoc """
  Readable diffs, GitHub style, without trusting the text.

    * Each line's colour comes from its first character: added (`+`), removed
      (`-`), a hunk header (`@@`) or a file header.
    * Lines of `.go` files are split into tokens (keywords, strings, comments,
      numbers, builtins) by one small regex, so Go reads as it does in an IDE.

  Every class comes from this module and the text is always escaped by HEEx:
  no HTML from the diff and no JavaScript. Diffs and tests are untrusted text.
  """
  use Phoenix.Component

  @go_token ~r/\/\/.*$|"(?:[^"\\]|\\.)*"?|`[^`]*`?|'(?:[^'\\]|\\.)*'?|\b\d[\w.]*|\b[A-Za-z_]\w*\b/
  @keywords ~w(break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var)
  @builtins ~w(any bool byte comparable complex64 complex128 error float32 float64 int int8 int16 int32 int64 rune string uint uint8 uint16 uint32 uint64 uintptr true false nil iota append cap clear close complex copy delete imag len make max min new panic print println real recover)

  @doc "A diff, coloured by line, with Go highlighted. Renders nothing for nil or empty text."
  attr :text, :string, default: nil

  def diff(assigns) do
    assigns = assign(assigns, :lines, lines(assigns.text))

    ~H"""
    <pre
      :if={@lines != []}
      class="text-xs bg-base-100 rounded p-2 mt-1 leading-5 whitespace-pre-wrap break-words"
    ><div :for={{kind, sign, tokens} <- @lines} class={line_class(kind)}><span class="select-none opacity-50">{sign}</span><span :for={{css, text} <- tokens} class={css}>{text}</span></div></pre>
    """
  end

  @doc false
  # {kind, sign, tokens} per line; tokens are {class or nil, text}.
  def lines(text) when text in [nil, ""], do: []

  def lines(text) do
    text
    |> String.trim_trailing("\n")
    |> String.split("\n")
    |> Enum.map_reduce(%{part: :header, go: false}, &line/2)
    |> elem(0)
  end

  defp line("diff --git " <> rest = l, _state),
    do: {{:file, "", plain(l)}, %{part: :header, go: String.ends_with?(rest, ".go")}}

  defp line("@@" <> _ = l, state), do: {{:hunk, "", plain(l)}, %{state | part: :hunk}}
  defp line(l, %{part: :header} = state), do: {{:meta, "", plain(l)}, state}
  defp line("+" <> code, state), do: {{:add, "+", tokens(code, state.go)}, state}
  defp line("-" <> code, state), do: {{:del, "-", tokens(code, state.go)}, state}
  defp line(" " <> code, state), do: {{:context, " ", tokens(code, state.go)}, state}
  defp line(l, state), do: {{:meta, "", plain(l)}, state}

  defp plain(text), do: [{nil, text}]

  defp tokens(code, false), do: plain(code)

  defp tokens(code, true) do
    @go_token
    |> Regex.split(code, include_captures: true, trim: true)
    |> Enum.map(&{token_class(&1), &1})
  end

  defp token_class("//" <> _), do: "opacity-60 italic"
  defp token_class(<<q, _::binary>>) when q in [?", ?`, ?'], do: "text-warning"
  defp token_class(<<d, _::binary>>) when d in ?0..?9, do: "text-info"
  defp token_class(word) when word in @keywords, do: "text-secondary"
  defp token_class(word) when word in @builtins, do: "text-accent"
  defp token_class(_plain), do: nil

  defp line_class(:add), do: "bg-success/15"
  defp line_class(:del), do: "bg-error/15"
  defp line_class(:hunk), do: "text-info opacity-80"
  defp line_class(:file), do: "font-semibold mt-2"
  defp line_class(_meta_or_context), do: nil
end
