# Changelog

## 0.1.1

- Keep Rails application initializers ahead of autoloading. In 0.1.0, configuring
  session isolation could cause Zeitwerk to miss custom acronyms and break boot
  even in test and production.

## 0.1.0

First public release of Railtree for Ruby 3.3+ and Rails 8.

- Run the same Rails app in multiple Git worktrees with isolated databases, session cookies, and local URLs.
- Keep existing development scripts and SQLite paths. Isolate PostgreSQL and MySQL databases automatically.
- Install with `bin/rails generate railtree:install`, then run `bin/worktree` in a linked checkout.
- Opt into Portless, Orca, Codex, Claude Code, and verified cleanup of local PostgreSQL databases.
