defmodule Macaw.Data.Source.Detector.Files do
  @moduledoc """
  The file change detector (spec/01 §4.5.1): a source over files detected by each file's
  mtime and size, where no watcher runs.

  Options: `name:` the source's name and `glob:` its files, both required; `map:` a
  function of a path answering what the file holds as a notice's `what`
  (`{:range, from, to}`, `{:identities, ids}` or `:all`), `:all` by default; `sees:`,
  `:all` by default. The file system is read through `list:` (`Path.wildcard/1`) and
  `stat:` (`File.stat/2` with POSIX times), so a host may give its own.

  Each poll lists and stats the files: a new, removed, or rewritten file (its mtime or size
  moved) is a notice of what `map:` says it holds, equal notices one; a file that can't be
  stated is removed. The first poll is `Change.all/1`: what was read before it may already
  have moved.
  """
  @behaviour Macaw.Data.Source.Detector

  alias Macaw.Data.Source.Change

  @impl true
  def init(_source, _context, opts) do
    with {:ok, opts} <-
           Macaw.Data.Options.known(opts,
             name: nil,
             glob: nil,
             map: fn _path -> :all end,
             sees: :all,
             list: &Path.wildcard/1,
             stat: &File.stat/2
           ) do
      faults =
        for key <- [:name, :glob], opts[key] == nil, do: {[key], :required}

      if faults == [], do: {:ok, Map.put(Map.new(opts), :last, nil)}, else: {:error, faults}
    end
  end

  @impl true
  def sees(%{sees: sees}), do: sees

  @impl true
  def detect(state, _ranges) do
    seen =
      for path <- state.list.(state.glob),
          {:ok, %File.Stat{mtime: mtime, size: size}} <- [state.stat.(path, time: :posix)],
          into: %{},
          do: {path, {mtime, size}}

    notices =
      case state.last do
        nil ->
          [Change.all(state.name)]

        last ->
          (Map.keys(seen) ++ Map.keys(last))
          |> Enum.uniq()
          |> Enum.filter(&(Map.get(seen, &1) != Map.get(last, &1)))
          |> Enum.map(&notice(state, &1))
          |> collapsed(state.name)
      end

    {:ok, notices, %{state | last: seen}}
  end

  defp notice(state, path) do
    case Change.new(state.name, state.map.(path)) do
      {:ok, change} -> change
      {:error, _faults} -> Change.all(state.name)
    end
  end

  # Equal notices one, and any `:all` the only one.
  defp collapsed(notices, name) do
    if Enum.any?(notices, &(&1.what == :all)), do: [Change.all(name)], else: Enum.uniq(notices)
  end
end
