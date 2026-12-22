# A delegate is a function calling its target (Pass 4); the defdelegate
# pass (with Pass 5, before references) adds a module-level :depends_on per
# `to:` target that has no module edge yet. Two keyword shapes pinned
# deliberately — Sourceror wraps keyword keys in {:__block__, _, [:to]}, so
# the matchers must tolerate wrapped AND plain forms, single- and multi-pair:
#   => Golden.Facade.normalize/1 -> Golden.Util.normalize/1 {:calls, :direct}
#      (single-pair `to:`), promoted to Golden.Facade -> Golden.Util
#   => Golden.Facade -> Golden.Data :depends_on   (two-pair `to: ..., as:`;
#      Golden.Data defines no from_field/1, so there is no call to promote)
# Pass 6: both aliases suppressed by these module edges.
# History: until the Sourceror keyword-shape fix these degraded to
# :references — a real under-extraction found by this golden's maiden run.
defmodule Golden.Facade do
  defdelegate normalize(value), to: Golden.Util

  defdelegate build(field), to: Golden.Data, as: :from_field
end
