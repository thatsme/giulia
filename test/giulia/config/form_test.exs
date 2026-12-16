defmodule Giulia.Config.FormTest do
  @moduledoc """
  Editing the configuration files through form fields changes the text of
  the edited values only: an unchanged form gives back every shipped file
  byte for byte, and an edit leaves every other character in place.
  """
  use ExUnit.Case, async: true

  alias Giulia.Config.{Files, Form, JsonText}

  defp shipped(name), do: File.read!(Files.default_path(name))
  defp all_shipped, do: Enum.map(Files.names(), &{&1, shipped(&1)})

  # The parts before and after the single region where `a` and `b` differ.
  defp only_change(a, b) do
    prefix = :binary.longest_common_prefix([a, b])
    suffix = :binary.longest_common_suffix([a, b])

    {binary_part(a, prefix, byte_size(a) - prefix - suffix),
     binary_part(b, prefix, byte_size(b) - prefix - suffix)}
  end

  defp field(fields, path),
    do: Enum.find(fields, &(&1.path == path)) || flunk("no field #{inspect(path)}")

  describe "JsonText.entries/1" do
    # Protects: every span points exactly at its value, for every shipped file.
    test "each entry's span holds its literal, which decodes to the value at its path" do
      for {name, text} <- all_shipped() do
        {:ok, entries} = JsonText.entries(text)
        decoded = Jason.decode!(text)

        for e <- entries do
          assert binary_part(text, e.start, e.stop - e.start) == e.literal, name

          assert Jason.decode!(e.literal) == get_path(decoded, e.path),
                 "#{name} #{inspect(e.path)}"
        end
      end
    end

    test "a container comes before its contents" do
      {:ok, [root, list, first, second]} = JsonText.entries(~s({"a": [1, 2]}))

      assert {root.path, list.path, first.path, second.path} == {[], ["a"], ["a", 0], ["a", 1]}
      assert {list.kind, first.kind} == {:array, :number}
    end

    test "escaped quotes in strings and keys are handled" do
      {:ok, entries} = JsonText.entries(~s({"k\\"q": "v\\"w", "n": null}))
      assert Enum.map(entries, & &1.path) == [[], [~s(k"q)], ["n"]]
      assert Enum.at(entries, 1).value == ~s(v"w)
    end

    test "invalid or empty text is refused" do
      assert {:error, _} = JsonText.entries("{")
      assert {:error, _} = JsonText.entries("")
    end
  end

  describe "JsonText.put/3" do
    test "putting every value's own literal back gives the same text" do
      for {name, text} <- all_shipped() do
        {:ok, entries} = JsonText.entries(text)

        for e <- entries do
          assert JsonText.put(text, e.path, e.literal) == {:ok, text},
                 "#{name} #{inspect(e.path)}"
        end
      end
    end

    test "only the value's text changes" do
      text = shipped("scoring.json")
      {:ok, new} = JsonText.put(text, ["heatmap", "weights", "centrality"], "0.35")

      assert only_change(text, new) == {"0", "5"}
      assert get_path(Jason.decode!(new), ["heatmap", "weights", "centrality"]) == 0.35
    end

    test "an invalid literal or an unknown path is refused" do
      text = shipped("relevance.json")

      assert {:error, "not a JSON value: 0.3.5"} =
               JsonText.put(text, ["duplicates", "high"], "0.3.5")

      assert {:error, "no value at /nope"} = JsonText.put(text, ["nope"], "1")
      assert {:error, _} = JsonText.put("{", [], "1")
    end
  end

  describe "JsonText.list_literal/2" do
    test "keeps a one-line list on one line" do
      assert JsonText.list_literal([~s("a"), ~s("b")], ~s(["x"])) == ~s(["a", "b"])
    end

    test "keeps a list of one item per line with its indentation" do
      old = "[\n      \"x\",\n      \"y\"\n    ]"
      assert JsonText.list_literal([~s("a")], old) == "[\n      \"a\"\n    ]"
    end

    test "an empty list is []" do
      assert JsonText.list_literal([], "[\n  1\n]") == "[]"
    end
  end

  describe "Form" do
    # Protects the reason for the form's design: saving an unchanged form
    # never rewrites a hand-formatted file.
    test "every shipped file comes back byte for byte from its unchanged form" do
      for {name, text} <- all_shipped() do
        {:ok, fields} = Form.fields(text)
        params = for f <- fields, f.kind != :group, into: %{}, do: {f.id, f.value}

        assert Form.put_values(text, params) == {:ok, text}, name
        assert Form.put_values(text, %{}) == {:ok, text}, name
      end
    end

    test "a number is written as typed; nothing else moves" do
      text = shipped("scoring.json")
      {:ok, fields} = Form.fields(text)
      f = field(fields, ["heatmap", "weights", "complexity"])

      assert f.value == "0.25"
      {:ok, new} = Form.put_values(text, %{f.id => "0.20"})
      assert only_change(text, new) == {"5", "0"}
      assert Giulia.Config.Editor.validate("scoring.json", new) == :ok
    end

    test "a boolean and a string are written as JSON" do
      text = ~s({"on": true, "name": "a"})
      {:ok, fields} = Form.fields(text)

      {:ok, new} =
        Form.put_values(text, %{
          field(fields, ["on"]).id => "false",
          field(fields, ["name"]).id => ~s(say "hi")
        })

      assert new == ~s({"on": false, "name": "say \\"hi\\""})
    end

    test "a list of text is one item per line and keeps its layout" do
      text = ~s({"one": ["a", "b"], "many": [\n    "x",\n    "y"\n  ]})
      {:ok, fields} = Form.fields(text)
      one = field(fields, ["one"])
      many = field(fields, ["many"])

      assert one.value == "a\nb"
      refute Enum.any?(fields, &(&1.path == ["one", 0]))

      {:ok, new} = Form.put_values(text, %{one.id => "a\nb\nc\n", many.id => "x"})
      assert new == ~s({"one": ["a", "b", "c"], "many": [\n    "x"\n  ]})
    end

    test "a list with the same values in other spacing is no change" do
      text = ~s({"one": ["a", "b"]})
      {:ok, [_root_group | _] = fields} = Form.fields(text)

      assert Form.put_values(text, %{field(fields, ["one"]).id => "\r\n a \r\n\r\nb\n"}) ==
               {:ok, text}
    end

    test "a list of pairs is one JSON value per line" do
      text = shipped("dispatch_invariants.json")
      {:ok, fields} = Form.fields(text)
      f = field(fields, ["implicit_functions"])

      assert f.kind == :lines
      assert f.value =~ ~s(["init",1])
      {:ok, new} = Form.put_values(text, %{f.id => f.value <> "\n[\"extra\", 2]"})
      assert ["extra", 2] in Jason.decode!(new)["implicit_functions"]
      assert Giulia.Config.Editor.validate("dispatch_invariants.json", new) == :ok
    end

    test "a list of objects is a group of fields per object" do
      text = shipped("enrichment_sources.json")
      {:ok, fields} = Form.fields(text)

      assert field(fields, ["sources"]).kind == :group
      assert field(fields, ["sources", 0]).kind == :group
      assert field(fields, ["sources", 0, "tool"]).kind == :string
    end

    test "$ keys are not fields; $description is the help of its object" do
      text = ~s({"$description": "root help", "a": {"$description": "a help", "x": 1}})
      {:ok, fields} = Form.fields(text)

      assert Enum.map(fields, & &1.path) == [["a"], ["a", "x"]]
      assert field(fields, ["a"]).help == "a help"
    end

    test "a value that is not a number, or a line that is not JSON, is refused" do
      text = ~s({"n": 1, "pairs": [["a", 1]]})
      {:ok, fields} = Form.fields(text)

      assert {:error, ~s(/n: "one" is not a number)} =
               Form.put_values(text, %{field(fields, ["n"]).id => "one"})

      assert {:error, "/pairs: [a, 1] is not a JSON value"} =
               Form.put_values(text, %{field(fields, ["pairs"]).id => "[a, 1]"})
    end

    test "null is edited as JSON text" do
      text = ~s({"x": null})
      {:ok, [f]} = Form.fields(text)

      assert f.kind == :json
      assert Form.put_values(text, %{f.id => " 3 "}) == {:ok, ~s({"x": 3})}
    end

    test "invalid text has no fields" do
      assert {:error, _} = Form.fields("{")
      assert {:error, _} = Form.put_values("{", %{})
    end
  end

  defp get_path(value, []), do: value

  defp get_path(value, [index | rest]) when is_integer(index),
    do: get_path(Enum.at(value, index), rest)

  defp get_path(value, [key | rest]), do: get_path(Map.fetch!(value, key), rest)
end
