# Changelog

## 0.1.0

First public release of Railtree for Ruby 3.3+ and Rails 8.

- Run the same Rails app in multiple Git worktrees with isolated databases, session cookies, and local URLs.
- Keep existing development scripts and SQLite paths. Isolate PostgreSQL and MySQL databases automatically.
- Install with `bin/rails generate railtree:install`, then run `bin/worktree` in a linked checkout.
- Opt into Portless, Orca, Codex, Claude Code, and verified cleanup of local PostgreSQL databases.

Apps using the former `rails_worktree` Git dependency should follow the
[migration guide](https://github.com/justinko/railtree#migrating-from-rails_worktree).
