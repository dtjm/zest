# Security modes

Specs can ask zest to run a program (`git branch`, `docker ps`, `npm run`, ...) to build a list of
suggestions. A security mode puts a hard limit on that, set by you and not by any spec, so you can
say what zest may execute and whether it may reach the network.

Set the mode in `~/.config/zest/config.yaml` (or `$XDG_CONFIG_HOME/zest/config.yaml`):

```yaml
mode: safe       # standard (default) | safe | paranoid
safe:
  allow: [jj]    # optional: more tools safe mode may run (see below)
```

`ZEST_SAFETY_MODE=safe` in the environment works too. If the file and the variable disagree, the
stricter one wins, so neither can loosen the other. If the file cannot be read or has an unknown
mode, zest runs as `paranoid`. Zest.app notices edits to the file without a restart.

`zest config` prints the mode in effect and where it came from, and `zest doctor` shows it too.
`zest config --check 'git fetch'` says what the mode would do with a command, without running it.

| | `standard` | `safe` | `paranoid` |
| --- | --- | --- | --- |
| Generator scripts of specs (`script:`, JavaScript `custom` generators) | run | **allowlisted tools only** | **never run** |
| Programs a script may start | anything | `git` (hardened) and your `safe.allow` list | none |
| Network access of those programs | yes | **none** (macOS sandbox) | n/a |
| Static suggestions, files, folders, history, commands on `PATH` | yes | yes | yes |
| Update check and install (Zest.app) | yes | **off** | **off** |
| Network requests by zest | update check only | **none** | **none** |

## Safe mode

Safe mode keeps the dynamic suggestions that are worth having (git branches, tags, stashes, changed
files) and removes the ways a spec could run arbitrary code or reach out.

A generator script runs only if all of this holds:

1. It is one plain command. Pipes, redirects (`2>/dev/null`), variables, globs, `$(...)`, `;`, `&&` and
   other shell syntax are refused rather than interpreted. The command is started directly, never
   through a shell. Many specs that pipe through `awk` or `sed` therefore return nothing in safe mode.
2. It names a tool on the list by name (not by path): `git`, plus whatever you put under `safe: allow:`.
   Tools you add run as they are, so only list ones you trust not to run other programs.
3. It starts with a scrubbed environment (`HOME`, `LANG`, `PATH` and a few others; no `GIT_*`,
   `DYLD_*`, `BASH_ENV`, ...), and only absolute `PATH` entries are searched.
4. It runs in a macOS sandbox (`sandbox-exec`) that denies all network operations, local sockets
   included. If `sandbox-exec` is missing, nothing runs.

### git

A repository can run programs through its own config: a cloned repo whose `.git/config` sets
`core.fsmonitor`, a pager or a diff driver makes a plain `git status` run them. In safe mode every
git call is rewritten to switch these off on the command line, where they beat every config file:

```
git --no-pager -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.editor=false
    -c core.sshCommand=/usr/bin/false -c core.askPass=/usr/bin/false -c credential.helper=
    -c protocol.allow=never -c gpg.program=/usr/bin/false ... <subcommand> ...
```

Beyond that:

- A spec cannot add its own `-c` or `--config-env`; options before the subcommand are limited to
  `-C`, `--git-dir`, `--work-tree`, `--no-optional-locks` and pathspec switches.
- Only inspection subcommands run: `status log show diff rev-list rev-parse for-each-ref ls-files
  ls-tree show-ref describe merge-base name-rev shortlog branch tag remote stash config`. `fetch`,
  `pull`, `push`, `clone`, `ls-remote`, `submodule` and external `git-<name>` programs are refused.
  `remote` is limited to listing, `stash` to `list`, `config` to reading.
- `diff`, `log`, `show` and `stash list` get `--no-ext-diff --no-textconv`. Options that run a program,
  write a file or verify a signature (`--ext-diff`, `--textconv`, `--output`, `--show-signature`,
  `%G` placeholders, ...) are refused, including their abbreviations (`--outp=file`).

Safe mode is about code execution and the network. It does not promise read-only: `git branch name`
would still create a branch if a spec asked for it.

## What paranoid mode guarantees

- zest starts no external program for a spec. Every generator script goes through one function,
  `ProcessShellRunner.run`, which refuses in paranoid mode (exit status 126, nothing executed).
  JavaScript in specs runs in JavaScriptCore with no file, network or process access of its own; its
  only way out is the same function.
- zest itself makes no network request. The only code that does is the updater, which is switched off.
- A unit test fails if any source file other than the reviewed ones starts a process or uses
  `URLSession`, so a new code path cannot quietly bypass the mode.

## What it does not cover

- The zsh integration (`zest.zsh`) runs inside your shell, as your own code.
- `zest gen` runs `<command> --help`; it goes through the same function, so safe mode refuses it for
  any command not on the list, and paranoid mode refuses it always.
- In safe mode, settings in git config that only a `git` subcommand outside the list could use
  (merge drivers, `filter.*` clean/smudge) are out of reach, but a `filter.*` definition in *your own*
  global git config is not overridden, since git needs it to decide what a file looks like.
- Zest.app itself is not sandboxed by macOS. In paranoid mode the guarantee comes from zest's own
  code (and the test that guards it); in safe mode the programs it starts are sandboxed by the kernel.
- Dynamic suggestions that need a program (git branches, docker containers, npm scripts) are empty.
