# rails_worktree

Run many checkouts of one Rails app side by side. Each Git worktree gets its own databases, session
cookies, and HTTPS URL, and is set up automatically when Orca, Claude Code, or
Codex creates it.

- **Databases**: a linked worktree uses `<name>_<identity>_development` and `<name>_<identity>_test`
  (plus roles such as `_queue`). The identity comes from the checkout's real path, not the branch.
  The main checkout keeps the usual names. Connection URLs that point a worktree at another
  checkout's database fail at boot.
- **Cookies**: in linked development checkouts, the session cookie key and any cookie name passed
  through `RailsWorktree.suffixed` get the identity appended.
- **URLs**: `bin/dev` runs Rails through [Portless](https://portless.sh), giving
  `https://<name>.localhost` for the main checkout and `https://<identity>.<name>.localhost` for
  worktrees. Development sets `config.hosts`, mailer and route URL options from it.
- **Setup**: `bin/worktree` links gitignored files (such as `config/master.key`) from the main
  checkout, runs `bin/setup`, prepares the isolated test database, and optionally seeds.

Production is unaffected and never inspects Git.

## Installation

Requires Node.js 24+ and Portless: `npm install -g portless@0.15.11`.

```ruby
# Gemfile
gem "rails_worktree", github: "justinko/rails_worktree"
```

```bash
bundle install
bin/rails generate rails_worktree:install --app-name myapp
```

The generator writes:

| File | Purpose |
| --- | --- |
| `config/worktree.yml` | App name and setup options |
| `bin/worktree` | Setup script |
| `bin/dev` | Starts Rails through Portless |
| `orca.yaml` | Orca runs `bin/worktree --skip-server` and waits for it before starting the agent |
| `.codex/environments/environment.toml` | Codex runs `bin/worktree --skip-server` when it creates a worktree |
| `.claude/settings.json` | A `SessionStart` hook runs `bin/worktree --agent-hook` |
| `.worktreeinclude` | Claude Code copies `config/master.key` into its worktrees |

Then use the helpers in `config/database.yml` for development and test:

```yaml
development:
  primary:
    <<: *default
    database: <%= RailsWorktree.database("development") %>
  queue:
    <<: *default
    database: <%= RailsWorktree.database("development", "queue") %>
    migrations_paths: db/queue_migrate
test:
  <<: *default
  database: <%= RailsWorktree.database("test") %>
```

Remove `config.action_mailer.default_url_options` from `config/environments/development.rb`.
If you use Rails authentication cookies, isolate them too:

```ruby
config.x.authentication_cookie_name = RailsWorktree.suffixed(:session_id)
```

## Configuration

```yaml
# config/worktree.yml
name: myapp                  # database prefix and Portless service name
databases: [queue, cable]    # extra development databases for setup output and cleanup
prune: false                 # automatically clean up registered PostgreSQL worktrees
link_files: [config/master.key]
require_master_key: false    # fail setup when no key is linked or set in RAILS_MASTER_KEY
seed: false                  # run db:seed after setup (skipped with --reset)
notes: ["Start jobs in another terminal: bin/jobs"]
```

Railtie options:

```ruby
config.rails_worktree.portless = false       # keep your own development URL settings
config.rails_worktree.session_store = false  # keep your own session store
```

Other helpers: `RailsWorktree.current` (the linked `GitWorktree` or nil), `RailsWorktree.identity`,
`RailsWorktree.app_url` (a `URI`), `RailsWorktree.url_options`.

## bin/worktree

```
bin/worktree                 set up, then start bin/dev
bin/worktree --skip-server   set up only
bin/worktree --reset         rebuild development and test databases
bin/worktree --agent-hook    set up a linked worktree once; no-op elsewhere
bin/worktree prune           remove registered orphan databases from this clone
bin/worktree archive         remove this linked checkout's databases before removal
```

`--agent-hook` sends progress to stderr and a summary (databases, URL) to stdout, which Claude
Code adds to the session context. A marker in the worktree's Git directory records a successful
setup, so worktrees already set up by Orca, Codex, or by hand are not set up again.

## Agent notes

- **Claude Code**: `SessionStart` covers `claude --worktree` sessions. It does not run when a
  session moves into a worktree mid-run or for subagent worktrees; run `bin/worktree --skip-server`
  there. Add `.claude/worktrees/` to `.gitignore` (the generator does).
- **Codex**: worktrees live in `~/.codex/worktrees` on a detached `HEAD`. The setup script finds the
  main checkout through `git worktree list`.
- **Orca**: `setupAgentStartupPolicy: wait-for-setup` holds the agent until setup succeeds.

## PostgreSQL cleanup

Automatic pruning is off by default. For a new app, enable it with

```bash
bin/rails generate rails_worktree:install --app-name myapp --prune
```

The app must use the PostgreSQL adapter with its own `pg` gem. SQLite apps can continue
using the normal setup and isolation features without installing `pg`. Leave pruning off
for SQLite and other adapters.

### Upgrading an existing app

Update the gem and keep your customized files. There is no need to rerun the generator,
edit Rails' `bin/setup`, or change a `bin/worktree` that already delegates to
`RailsWorktree::Setup.new(APP_ROOT).run(ARGV)`.

1. Keep the existing app name in `config/worktree.yml`. List every additional development
   role under `databases` and add `prune: true`.
2. Configure the callback below first if the app needs to release external resources.
3. For Orca, add the archive script alongside the existing setup script in `orca.yaml`.

```yaml
scripts:
  setup: |
    #!/usr/bin/env bash
    bin/worktree --skip-server
  archive: |
    #!/usr/bin/env bash
    bin/worktree archive
setupAgentStartupPolicy: wait-for-setup
```

Run `bin/worktree --skip-server` in each existing linked checkout with the updated gem,
`prune: true`, and its original PostgreSQL cluster. This keeps its checkout UUID and
records the cluster and roles during Rails database preparation. Do this **before**
removing the checkout. A main-checkout `bin/worktree prune` can discover live paths
and delete verified orphans, but cannot establish which cluster another checkout used.

If a checkout was removed before its cluster was recorded, cleanup retains its
registration and reports the missing server information. Review its databases manually.
Unregistered databases are also left alone. Setup cannot distinguish an unregistered
previous occupant of a path from an existing checkout on first rollout.

### Lifecycle

Before removing a linked checkout, stop its servers, workers and database clients, then
run `bin/worktree archive` inside it. This deletes its databases and clears the setup
marker. It refuses the main checkout and never removes files from the working tree.

You can run `archive` manually and then let Orca run it again. The registration keeps
the original PostgreSQL cluster and roles. If the databases are already absent on that
cluster, the command succeeds without repeating the callback. A missing or mismatched
cluster still stops cleanup. To resume work instead, run `bin/worktree --skip-server`
to prepare the databases again.

After the checkout disappears from Git and disk, the next prune verifies the database
set is gone and removes the registration.
Orca can skip the archive hook during automatic deletion. Run `bin/worktree prune` from
any checkout for immediate cleanup. Both explicit commands require development and
can clean up previously prepared registrations even after automatic pruning is disabled.

With `prune: true`, linked development setup registers checkouts after linking credentials
and prunes before `bin/setup` can run `db:prepare`. It skips the extra Rails boot when
there are no candidates. A completed `--agent-hook` remains a no-op. Direct calls to
`bin/setup` bypass this feature.

Each clone records canonical checkout paths, database identities, instance UUIDs,
PostgreSQL cluster identifiers and prepared development roles in
`<name>-worktrees.json` in Git's common directory. Updates use a lock and atomic writes.
The corresponding `<name>-instance` marker lives in each checkout's Git directory.
Rerunning setup or switching branches preserves data and remembers roles prepared
on earlier branches. Only setup inside a replacement checkout can reclaim databases
registered to the previous instance at the same path.

### Before dropping databases

To release resources recorded in the development primary, set a zero-argument callback
in `config/environments/development.rb`. For example, an app that tracks preview servers
could use

```ruby
config.rails_worktree.before_database_drop = -> {
  PreviewResource.release_local_previews!
}
```

Cleanup boots the calling checkout's code in development. After validating the set, it
calls the hook once for the set before any drop. Models that inherit the application's
primary connection use the targeted worktree's database. Models with independent
connections keep those connections. The original primary configuration is restored
afterward. Raise on failure to retain the databases and registration for retry.

Make the callback safe to retry and tolerant of older schemas. An interruption after
the callback but before the first drop can repeat it. The primary is dropped first.
If it is already absent, cleanup skips the callback and verifies any remaining databases.
This hook applies only to worktree cleanup, including archive. Ordinary Rails database
tasks and `--reset` keep their existing behavior.

### Safety and troubleshooting

- Prune requires both Git and the filesystem to confirm removal. It skips unregistered
  names, including databases from other clones. A missing directory still listed by Git
  is preserved. Inspect `git worktree list --porcelain` and resolve stale worktree records
  before retrying. Preserve registry files and instance markers.
- Only exact names from `RailsWorktree.database` are eligible, covering the linked
  development primary, the registered development roles, test, and numeric test workers
  such as `_test_0` and `_test_15`. Main and production databases are excluded.
- Development and test must share one local PostgreSQL server on a Unix socket or
  loopback address. Setup and cleanup need access to the `postgres` maintenance database
  and permission to read `pg_catalog.pg_control_system()`. Cleanup checks the cluster
  identifier on every connection, including when the server has no matching databases.
  If the cluster changed, restore the original connection settings and retry.
- When Rails creates an empty database without migrations or a schema dump, worktree
  setup initializes its Rails environment metadata. It never backfills missing metadata
  on an existing database.
- Every existing target must have matching Rails environment metadata. Missing or
  unexpected metadata, an active connection, or changed ownership prevents cleanup.
  The gem rechecks the inventory and never terminates sessions. Investigate the reported
  database before retrying.
- Failed registrations remain available for retry. An unrelated orphan failure warns
  during setup. A failed replacement stops setup before migrations. Explicit cleanup
  exits nonzero on failure. Retry `bin/worktree prune` for orphans, `bin/worktree archive`
  for a live checkout, or `bin/worktree --skip-server` for a replacement.

For apps without worktree cleanup, the manual Rails alternative from a **linked
checkout only** is

```bash
bin/rails db:drop
RAILS_ENV=test bin/rails db:drop
```

## Development

Install the PostgreSQL server tools, including `pg_config`, to run integration tests.
The suite starts a disposable socket-only cluster under a temporary directory, with
separate test credentials. No existing application server or database is needed.
Integration tests skip locally when the tools are missing and are required in CI.

```bash
bundle install
bundle exec rake test
```
