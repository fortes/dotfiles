# TEMPORARY: removing `dev create --shared-state` (delete before merging)

This branch drops `--shared-state`. Every container now keeps its logins in its own `~/containers/<name>/state`. gh's login can be copied between containers (`cp -a ~/containers/<other>/state/gh ~/containers/<name>/state/`); Claude Code and Codex get signed in per container, since copies of their logins may sign each other out. It also drops what `dev` and `script/doctor` kept for containers made before each had its own port and the shared SSH host key, and makes Apple's container opt-in on the Mac: setup no longer installs it, and `dev` no longer starts its service (it says when it's down). Nothing changes for podman on Linux. This is the checklist for agents on machines that run dev containers. Work through it, report back (section 5), and the file gets deleted before the merge.

On the homelab, containers belong to the `dev` user (`ssh dev@localhost`); its `~/.local/bin/dev` is stowed from its own dotfiles clone. Also check the admin account for a `~/containers` (`script/doctor` warns about containers there). The Mac has no containers and no `~/containers/.state` any more, so it only needs the optional test at the end of section 4. Already checked there: with the service down, `dev list` and `dev proxy dev-default` fail within a second without starting anything.

Never print token contents (`.credentials.json`, `hosts.yml`, `auth.json`); names, sizes, owners and times are fine.

## 1. Look before changing anything (about 5 minutes, no fixes)

A homelab container lost its Claude Code and gh logins on a plain `dev recreate` (no `dev rm`/`dev create`). That shouldn't happen: recreate keeps `state/`. Record what's there first:

```sh
ls -la ~/containers/                                 # a .state folder means shared state was used
for d in ~/containers/*/; do ls -ld "${d}state"; done # a link to ../.state = a shared container
ls -lan ~/containers/<name>/state/ ~/containers/<name>/state/claude ~/containers/<name>/state/gh
podman start <name>
podman container inspect <name> --format '{{range .Mounts}}{{.Source}} -> {{.Destination}}{{"\n"}}{{end}}'
podman exec <name> bash -c 'echo "$CLAUDE_CONFIG_DIR $GH_CONFIG_DIR"; ls -lan /state /state/claude /state/gh'
# Logins written outside /state, by a session that ran without CLAUDE_CONFIG_DIR or GH_CONFIG_DIR
podman exec <name> bash -c 'ls -la ~/.claude.json ~/.claude ~/.config/gh'
```

Note for the affected container: was its `state` a link? Are `claude/.credentials.json`, `claude/.claude.json` and `gh/hosts.yml` there, and when were they last written compared with the recreate? Do owners match the `dev` user's UID, or are some subuids (written by root inside)? Does the mount source match the folder you'd expect? Is anything in the last command's folders (that's lost on every recreate)? If the cause isn't clear within a few minutes, write down what you saw and move on.

## 2. Switch to the branch

First, still on `main`, run `script/doctor` as the account that runs containers, and `dev recreate` every container its "Dev containers" section says predates this setup. The branch drops that check along with what fixes it: a missing `port`, or a container's own old SSH host key, which a recreate on the branch would swap without clearing `known_hosts.dev`, so `ssh dev-<name>` would then fail with "REMOTE HOST IDENTIFICATION HAS CHANGED".

Then, in each account's dotfiles clone that runs `dev` (and the admin account's, for `make test`):

```sh
git fetch origin && git switch remove-shared-state
```

`dev` and its completion are stowed as links, so nothing needs restowing; open a new shell for the completion.

## 3. Convert shared containers

Shared containers start over with logins of their own (signing in again once is fine). Only after step 1, since this deletes what it looks at. For each container whose `state` is a link to `../.state`:

```sh
dev stop <name>
rm ~/containers/<name>/state   # only the link
dev recreate <name>            # makes an empty state/
```

Once no container links to it, delete the shared folder: `podman unshare rm -rf ~/containers/.state` (unshare removes files an agent's sudo wrote, owned by other subuids). Then sign each converted container in: `claude auth login`, `codex login --device-auth`, `gh auth login`, or copy another container's `gh/` folder as above.

## 4. Tests

As the account that runs containers (`dev` on the homelab):

1. `make test` in the admin account's clone passes.
2. `dev create --shared-state x` fails with `Unknown option --shared-state`, and leaves no `~/containers/x`.
3. `dev create state-test`: `ls -ld ~/containers/state-test/state` is a real directory, `drwx------`, holding `antigravity claude codex gemini gh`.
4. Logins survive a recreate (the step 1 bug):
   - `cp -a ~/containers/<signed-in container>/state/gh ~/containers/state-test/state/`
   - `dev state-test`, then inside: `claude auth login`; `gh auth status` and `claude auth status` both show signed in; `touch /state/claude/recreate-marker`.
   - Exit, `dev recreate state-test`, then inside again: both still signed in and `/state/claude/recreate-marker` is there.
5. `dev list` shows `state-test` with its port, and `ssh dev-state-test true` exits 0 without prompting.
6. Inside `state-test`: `~/dotfiles/script/doctor` reports `/state mounted, with Claude Code's, Codex's, agy's and gh's folders`.
7. `dev help` and `dev create --help` don't mention shared state; in a new shell, `dev create --<Tab>` offers only `--publish --help`.
8. `dev rm state-test`: the prompt lists `state/ (its agent logins) and env (its tokens)`, and after typing the name `~/containers/state-test` is gone.
9. Optional, Remote Control: in a container signed in with `claude auth login` (not a `setup-token` token, which can't use it), run `claude`, then `/remote-control`, and connect from the app. After `dev recreate`, `claude --continue` then `/remote-control` connects again; the old connection doesn't come back by itself.

Optional, on the Mac once Apple's container works again (README, macOS: Apple container): tests 2, 3, 4, 5 and 8, signing gh in inside `state-test` (`gh auth token | container exec --interactive state-test gh auth login --with-token`) since there's no container to copy from; `ls -ld` shows `drwx------@` there. `dev` no longer resolves `state` with `pwd -P` before mounting it, which only mattered for links. Its service currently fails to start on the Mac ("cannot find any plugins with type network").

## 5. Report back

- What step 1 found, and whether it explains the lost logins
- Which containers needed a recreate in step 2, which were converted in step 3, and whether `~/containers/.state` is gone
- Test results, with output for anything that failed

`script/doctor` gets no check for leftover links: they're a one-time migration, covered here.

## After the merge

In each clone that switched in step 2: `git switch main && git pull`.
