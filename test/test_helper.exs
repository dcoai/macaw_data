# Every module loaded first, as a release loads them (macaw_data#289): a call into one not
# yet loaded waits on the busy code server, which under load outlasts a 5 s deadline.
:ok = Macaw.Data.Test.Preload.all()

# `:benchmark` tests state a timing and gate nothing: `mix test --only benchmark`. Where
# MACAW_DATA_BREADCRUMBS names a directory (CI's Zig `test` job), a trail of the tests
# started and finished is written there, so a VM that dies mid-suite names the tests it was
# running (`Macaw.Data.Test.Breadcrumb`, macaw_data#472).
ExUnit.start(
  exclude: [:benchmark],
  formatters:
    [ExUnit.CLIFormatter, Surfex.ExUnitFormatter] ++ Macaw.Data.Test.Breadcrumb.formatters()
)
