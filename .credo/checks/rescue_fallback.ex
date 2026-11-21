defmodule Thatsme.Credo.Check.RescueFallback do
  use Credo.Check,
    base_priority: :high,
    category: :warning,
    explanations: [
      check: """
      A rescue clause that returns a literal swallows the exception and
      masks the failure. Let it crash, reraise, or return the exception.
      """
    ]

  @impl true
  def run(%SourceFile{} = source_file, params) do
    issue_meta = IssueMeta.for(source_file, params)
    Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
  end

  defp traverse({op, _meta, args} = ast, issues, issue_meta)
       when op in [:try, :def, :defp] and is_list(args) and args != [] do
    new_issues =
      for {:->, meta, [_pattern, body]} <- rescue_clauses(List.last(args)),
          literal?(body),
          do: issue_for(issue_meta, meta[:line])

    {ast, new_issues ++ issues}
  end

  defp traverse(ast, issues, _issue_meta), do: {ast, issues}

  defp rescue_clauses(kw) when is_list(kw) do
    if Keyword.keyword?(kw), do: Keyword.get(kw, :rescue, []), else: []
  end

  defp rescue_clauses(_), do: []

  defp literal?({:__block__, _, exprs}) when is_list(exprs), do: literal?(List.last(exprs))
  defp literal?(body), do: Macro.quoted_literal?(body)

  defp issue_for(issue_meta, line_no) do
    format_issue(issue_meta,
      message: "rescue returns a literal: exception swallowed, failure masked",
      trigger: "rescue",
      line_no: line_no
    )
  end
end
