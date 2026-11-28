defmodule AtavachronWeb.Prose do
  @moduledoc """
  Claude's summaries, readable and still untrusted.

  A small subset of Markdown, parsed here: paragraphs, headings, bullet and
  numbered lists, fenced code blocks, **bold** and `code`. Nothing else is
  interpreted: no links, no images and no HTML, so untrusted text can't make
  the page load anything or point anywhere. Every class comes from this module
  and HEEx escapes all of the text.
  """
  use Phoenix.Component

  @inline ~r/`[^`\n]+`|\*\*/
  @mark ~r/\A(?:`[^`\n]+`|\*\*)\z/
  @item ~r/^(\s*)([-*+]|\d{1,3}[.)])\s+(.*)$/
  @heading ~r/^#+\s+(.*)$/
  @fence ~r/^\s*```/
  @code "font-mono text-xs bg-base-300 rounded px-1"

  @doc "Claude's text as paragraphs, lists and code. Renders nothing for nil or empty text."
  attr :text, :string, default: nil

  def prose(assigns) do
    assigns = assign(assigns, :blocks, blocks(assigns.text))

    ~H"""
    <div :if={@blocks != []} class="text-sm leading-relaxed space-y-2">
      <.block :for={block <- @blocks} block={block} />
    </div>
    """
  end

  # phx-no-format keeps `mix format` from adding whitespace between the spans.
  defp block(%{block: {:code, code}} = assigns) do
    assigns = assign(assigns, :code, code)

    ~H"""
    <pre class="text-xs bg-base-100 rounded p-2 whitespace-pre-wrap break-words">{@code}</pre>
    """
  end

  defp block(%{block: {:list, items}} = assigns) do
    assigns = assign(assigns, :items, items)

    ~H"""
    <ul class="space-y-1">
      <li :for={{level, marker, tokens} <- @items} class={["flex gap-2", indent(level)]} phx-no-format><span class="opacity-60 shrink-0">{marker}</span><span class="min-w-0 break-words"><span :for={{css, text} <- tokens} class={css}>{text}</span></span></li>
    </ul>
    """
  end

  defp block(%{block: {kind, tokens}} = assigns) do
    assigns = assign(assigns, tokens: tokens, css: block_class(kind))

    ~H"""
    <p class={@css} phx-no-format><span :for={{css, text} <- @tokens} class={css}>{text}</span></p>
    """
  end

  defp block_class(:heading), do: "font-semibold"
  defp block_class(:paragraph), do: "whitespace-pre-line break-words"

  defp indent(0), do: nil
  defp indent(1), do: "pl-5"
  defp indent(_deeper), do: "pl-10"

  @doc false
  # Blocks: {:paragraph, tokens}, {:heading, tokens}, {:code, text} and
  # {:list, [{level, marker, tokens}]}; tokens are {class or nil, text}.
  def blocks(text) when text in [nil, ""], do: []

  def blocks(text) do
    {done, open} =
      text
      |> String.replace("\r\n", "\n")
      |> String.split("\n")
      |> Enum.reduce({[], nil}, &step/2)

    done |> flush(open) |> Enum.reverse() |> Enum.map(&finish/1)
  end

  defp step(line, {done, {:code, lines}}) do
    if Regex.match?(@fence, line),
      do: {flush(done, {:code, lines}), nil},
      else: {done, {:code, [line | lines]}}
  end

  defp step(line, {done, open}) do
    cond do
      Regex.match?(@fence, line) ->
        {flush(done, open), {:code, []}}

      String.trim(line) == "" ->
        {flush(done, open), nil}

      heading = Regex.run(@heading, line, capture: :all_but_first) ->
        {[{:heading, hd(heading)} | flush(done, open)], nil}

      item = Regex.run(@item, line, capture: :all_but_first) ->
        add_item(item, done, open)

      match?({:list, _}, open) and String.starts_with?(line, [" ", "\t"]) ->
        {:list, [{level, marker, text} | items]} = open
        {done, {:list, [{level, marker, text <> " " <> String.trim(line)} | items]}}

      match?({:paragraph, _}, open) ->
        {:paragraph, lines} = open
        {done, {:paragraph, [line | lines]}}

      true ->
        {flush(done, open), {:paragraph, [line]}}
    end
  end

  defp add_item([spaces, marker, text], done, open) do
    item = {min(div(String.length(spaces), 2), 2), bullet(marker), text}

    case open do
      {:list, items} -> {done, {:list, [item | items]}}
      _other -> {flush(done, open), {:list, [item]}}
    end
  end

  defp bullet(marker) when marker in ["-", "*", "+"], do: "•"
  defp bullet(number), do: number

  defp flush(done, nil), do: done
  defp flush(done, {:list, items}), do: [{:list, Enum.reverse(items)} | done]
  defp flush(done, {kind, lines}), do: [{kind, lines |> Enum.reverse() |> Enum.join("\n")} | done]

  defp finish({:code, text}), do: {:code, text}
  defp finish({:list, items}), do: {:list, for({l, m, t} <- items, do: {l, m, inline(t)})}
  defp finish({kind, text}), do: {kind, inline(text)}

  @doc false
  # `code` and **bold**; code inside bold is both. An unpaired ** is shown as written.
  def inline(text) do
    parts = Regex.split(@inline, text, include_captures: true)
    pairs = Enum.count(parts, &(&1 == "**")) |> div(2)

    {tokens, _state} = Enum.map_reduce(parts, {false, pairs * 2}, &token/2)
    Enum.reject(tokens, &match?({_css, ""}, &1))
  end

  defp token("**", {bold, left}) when left > 0, do: {{nil, ""}, {not bold, left - 1}}

  defp token(part, {bold, _left} = state) do
    if part != "**" and Regex.match?(@mark, part),
      do: {{code_class(bold), String.slice(part, 1..-2//1)}, state},
      else: {{if(bold, do: "font-semibold"), part}, state}
  end

  defp code_class(false), do: @code
  defp code_class(true), do: @code <> " font-semibold"
end
