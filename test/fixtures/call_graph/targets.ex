# Callees for the call-graph comparison fixtures. Each construct in the other
# files calls its own function here, so a construct whose edge is lost cannot
# hide behind another construct reaching the same callee.
defmodule CG.Target do
  def remote_pipe(x, y), do: {x, y}
  def alias_pipe(x, y), do: {x, y}
  def chain_b(x, y), do: {x, y}
  def captured(x), do: x
  def delegated(x), do: x
  def in_fn(x), do: x
  def in_for(x), do: x
  def in_with(x), do: x
  def in_rescue(x), do: x
  def in_after(x), do: x
  def up(x), do: x
end

defmodule CG.Util do
  def imported_cap(x), do: x
  def imported_only(x), do: x
  def imported_except(x), do: x
  def excluded(x), do: x
end

defmodule CG.Injected do
  def injected(x), do: x
end
