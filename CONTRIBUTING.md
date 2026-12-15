# Contributing

Thank you for helping. Bug reports and ideas are welcome as
[issues](https://github.com/MartinGallagher-code/binnacle/issues).

## The contributor licence agreement

binnacle is GPL-3.0-or-later, and may also be offered under commercial
licences. So that a contribution can be offered both ways, every pull
request needs its author's agreement to the
[contributor licence agreement](https://github.com/MartinGallagher-code/binnacle/blob/main/CLA.md).
You keep the copyright in your work. Agree by leaving this line in the
pull request's description (the template has it):

> I have read CLA.md and agree to it for this contribution and my later ones.

Once is enough: it covers your later pull requests too. A pull request
without it is not merged. If you contribute for an employer, check first
that they allow it.

## Making a change

`CLAUDE.md` sets out the checks, `PUBLISHING.md` how the version moves,
and CI runs them all:

- Every pull request raises the version in all seventeen places
  (`pyproject.toml` and `VERSION` in each module under `binnacle/`) and
  opens `CHANGELOG.md` with that version's own dated section.
  `bash tests/check_version.sh origin/main` checks it.
- `bash tests/run_tests.sh` passes; a change to a tool comes with its tests.
- Each tool stays one file with no dependencies beyond the standard
  library, and runs on Python 3.6 (`bash tests/check_python_compat.sh`).
