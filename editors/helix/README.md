# Helix Configuration for zals (Ansible Language Server)

Helix supports the Language Server Protocol natively through declarative configuration in `languages.toml`. No external plugin is required.

## Prerequisites

Ensure `zals` is installed and available in your `PATH`:

```sh
# macOS / Linux (Homebrew)
brew tap kksat/tap
brew install zals

# Linux / macOS / Windows (pip)
pip install zals
```

Verify the installation:

```sh
zals --version
```

## Setup

Copy or append the contents of [`languages.toml`](languages.toml) to your Helix configuration:

* **Global (Linux/macOS):** `~/.config/helix/languages.toml`
* **Global (Windows):** `%APPDATA%\helix\languages.toml`
* **Project-local:** `.helix/languages.toml` at the repository root

The file defines the `zals` language server (`[language-server.zals]`, with its `ansible.*` configuration) and the `ansible` language (file associations, workspace roots, and indentation settings).

### File associations

The file-type globs are deliberately scoped, following the same philosophy as the [Neovim guide](../../docs/neovim.md): convention directories such as `tasks/`, `vars/`, or `meta/` are only claimed when they live under `roles/`, `playbooks/`, `ansible_collections/`, `host_vars/`, or `group_vars/`. An unanchored `**/tasks/*.yml` glob would also claim convention directories in unrelated repositories (for example a Node project's `src/tasks/x.yml`). Filename entries cover `site`, `galaxy`, `requirements`, and `execution-environment` YAML in both extensions, and `**/roles/**/templates/*.j2` attaches zals to role Jinja templates: zals serves `.j2` buffers regardless of language id, so variable navigation works inside templates.

Standalone role repositories — `tasks/`, `vars/`, `defaults/`, `handlers/`, `meta/`, and `templates/` at the repository root, without a `roles/<name>/` path segment — are not auto-detected, because unanchored globs would misclassify unrelated YAML. For such repositories, add explicit filename entries for the files you edit (for example `"tasks/main.yml"`), or open the buffer and run `:set-language ansible` to attach zals manually.

### Coexisting with `yaml-language-server`

If you also write generic YAML and use `yaml-language-server`, you can configure Helix to use both servers:

```toml
[[language]]
name = "yaml"
language-servers = [ "zals", "yaml-language-server" ]
```

## Settings Reference

The following `ansible.*` settings are supported by `zals`:

| Setting | Type | Default | Description |
|---|---|---|---|
| `ansible.ansible.path` | string | `"ansible"` | Path to the `ansible` executable. |
| `ansible.ansible.useFullyQualifiedCollectionNames` | boolean | `true` | Suggest FQCN module names in completions. |
| `ansible.completion.provideRedirectModules` | boolean | `true` | Include redirected modules in completions. |
| `ansible.completion.provideModuleOptionAliases` | boolean | `true` | Include module option aliases in completions. |
| `ansible.validation.enabled` | boolean | `true` | Enable validation and diagnostics. |
| `ansible.validation.lint.enabled` | boolean | `false` | Enable `ansible-lint` diagnostics. |
| `ansible.validation.lint.path` | string | `"ansible-lint"` | Path to the `ansible-lint` executable. |
| `ansible.validation.lint.arguments` | string | `""` | Extra command-line arguments passed to `ansible-lint`. |
| `ansible.validation.lint.autoFixOnSave` | boolean | `false` | Apply `ansible-lint` fixes on save. |
| `ansible.python.venvPath` | string | `".venv"` | The one virtual environment whose collections are searched, relative to the workspace root. |
| `ansible.workspace.rootMarker` | string | `".git"` | File or directory name that marks a workspace. |
| `ansible.workspace.missingGitWarning` | boolean | `true` | Warn once when an opened folder has no workspace. |

## Keybindings

Well-known Helix defaults for zals LSP features:

| LSP Action | Helix Shortcut |
|---|---|
| Show documentation on hover | `space` + `k` |
| Jump to definition | `g` + `d` |
| Jump to implementation (role main task) | `g` + `i` |
| Find references | `g` + `r` |
| Apply code action (e.g. debug task) | `space` + `a` |
| Document outline / symbols | `space` + `s` |
| Diagnostics list | `space` + `d` |
| Rename symbol | `space` + `r` |

## Troubleshooting

* **Check LSP status in Helix:** Open an Ansible file and run `:lsp-workspace-command` or `:check` in Helix.
* **View language server logs:** Run `:log-open` inside Helix to view Helix's LSP communication logs.
* **Verify `zals` command:** Run `which zals` in your terminal to ensure the binary is in the `PATH` that Helix inherits.
