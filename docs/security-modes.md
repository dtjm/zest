# Security modes

Specs can ask zest to run a program (`git branch`, `docker ps`, `npm run`, ...) to build a list of
suggestions. A security mode puts a hard limit on that, set by you and not by any spec, so you can
say what zest may execute and whether it may reach the network.

Set the mode in `~/.config/zest/config.yaml` (or `$XDG_CONFIG_HOME/zest/config.yaml`):

```yaml
mode: paranoid   # standard (default) | paranoid
```

`ZEST_SAFETY_MODE=paranoid` in the environment works too. If the file and the variable disagree, the
stricter one wins, so neither can loosen the other. If the file cannot be read or has an unknown
mode, zest runs as `paranoid`. Zest.app notices edits to the file without a restart.

`zest config` prints the mode in effect and where it came from. `zest doctor` shows it too.

| | `standard` | `paranoid` |
| --- | --- | --- |
| Generator scripts of specs (`script:`, JavaScript `custom` generators) | run | **never run** |
| Static suggestions, files, folders, history, commands on `PATH` | yes | yes |
| Update check and install (Zest.app) | yes | **off** |
| Network requests by zest | update check only | **none** |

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
- `zest gen` runs `<command> --help`; it is blocked too, since it goes through the same function.
- Zest.app is not sandboxed by macOS. The guarantee comes from zest's own code, not from the kernel.
- Dynamic suggestions that need a program (git branches, docker containers, npm scripts) are empty.
