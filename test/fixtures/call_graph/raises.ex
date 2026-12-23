defmodule CG.PlainError do
  defexception message: "plain"
end

defmodule CG.ArgsError do
  defexception [:message]

  @impl true
  def exception(value), do: %__MODULE__{message: inspect(value)}

  def fail(value), do: raise(__MODULE__, value)
end

defmodule CG.ReraisedError do
  defexception message: "reraised"
end

defmodule CG.Raises do
  alias CG.ArgsError, as: Aliased

  def plain, do: raise(CG.PlainError)
  def with_args(x), do: raise(Aliased, x)
  def text, do: raise("no project exception")

  def again(fun) do
    fun.()
  rescue
    _ -> reraise CG.ReraisedError, __STACKTRACE__
  end

  def again_with(fun) do
    fun.()
  rescue
    _ -> reraise CG.ReraisedError, [message: "x"], __STACKTRACE__
  end
end
