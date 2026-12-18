.PHONY: setup check-hooks help test test-summary lint lint-workflows lint-docs check-links check-conf check-i18n check-site install uninstall check release tag version auto-patch

SCRIPT = tm_exclusions.sh
# Pinned test interpreter: /bin/bash (Bash 3.2 on macOS, which is what the
# project targets; the system bash on Linux, so Linux CI does not check 3.2).
# A newer bash first in PATH never leaks into the suites: TEST_SHIM_DIR holds
# a `bash` symlink to TEST_BASH (see scripts/test-shim.sh: per-user 700 dir,
# hard refusal on a planted symlink, foreign owner or wrong mode) and is
# exported first in PATH for test recipes only (below). Covers `env`,
# shebangs, hook internals and tmux panes. Override the interpreter with:
# make test TEST_BASH=/path/to/bash
ifneq (,$(filter test test-summary check-conf check-i18n check-site check lint,$(MAKECMDGOALS)))
ifeq ($(origin TEST_BASH),undefined)
TEST_BASH := $(shell \
  if [ -x /bin/bash ]; then echo /bin/bash; \
  else \
    path=$$(command -v bash) || exit 1; \
    case "$$path" in (/*) ;; (*) path="$$PWD/$$path";; esac; \
    printf '%s\n' "$$path"; \
  fi)
endif
_TEST_SHIM_WANT = $(or $(TEST_SHIM_DIR),)
override TEST_SHIM_DIR := $(shell TEST_BASH="$(TEST_BASH)" TEST_SHIM_DIR="$(_TEST_SHIM_WANT)" "$(TEST_BASH)" scripts/test-shim.sh)
$(if $(TEST_SHIM_DIR),,$(error test shim setup failed — see scripts/test-shim.sh output above))
export PATH := $(TEST_SHIM_DIR):$(PATH)
export TEST_BASH TEST_SHIM_DIR
endif
# Homebrew bin if writable (typical Apple Silicon), else /usr/local/bin.
# Override with: make install PREFIX=/some/bin
PREFIX ?= $(shell \
  bp=""; \
  if [ -n "$$HOMEBREW_PREFIX" ]; then bp="$$HOMEBREW_PREFIX"; \
  elif command -v brew >/dev/null 2>&1; then bp=$$(brew --prefix 2>/dev/null); fi; \
  if [ -n "$$bp" ] && [ -d "$$bp/bin" ] && [ -w "$$bp/bin" ]; then echo "$$bp/bin"; \
  else echo /usr/local/bin; fi)
INSTALL_NAME = tm-exclusions
SHARE_DIR ?= $(abspath $(PREFIX)/../share/tm-exclusions)
ZSH_COMPLETION_DIR ?= $(abspath $(PREFIX)/../share/zsh/site-functions)
ZSH_COMPLETION = _$(INSTALL_NAME)
BASE_BRANCH ?= master
INSTALL_BIN = /usr/bin/install
RM_BIN = /bin/rm
RMDIR_BIN = /bin/rmdir

# Auto-detect whether elevation is required for install/uninstall.
# Override with: make install SUDO= (skip) or make install SUDO=sudo (force)
SUDO := $(shell \
  prefix_ok=''; share_ok=''; zsh_ok=''; \
  if [ -d "$(PREFIX)" ]; then \
    if [ -w "$(PREFIX)" ]; then prefix_ok=1; fi; \
  elif [ -w "$(dir $(PREFIX))" ]; then \
    prefix_ok=1; \
  fi; \
  if [ -d "$(SHARE_DIR)" ]; then \
    if [ -w "$(SHARE_DIR)" ]; then share_ok=1; fi; \
  elif [ -w "$(dir $(SHARE_DIR))" ]; then \
    share_ok=1; \
  fi; \
  zsh_parent="$(ZSH_COMPLETION_DIR)"; \
  while [ ! -e "$$zsh_parent" ] && [ "$$zsh_parent" != / ]; do \
    zsh_parent=$$(dirname "$$zsh_parent"); \
  done; \
  if [ -d "$$zsh_parent" ] && [ -w "$$zsh_parent" ]; then zsh_ok=1; fi; \
  if [ -n "$$prefix_ok" ] && [ -n "$$share_ok" ] && [ -n "$$zsh_ok" ]; then echo ''; \
  else echo 'sudo'; fi)

# Guard: install paths are embedded in shell source as single-quoted literals,
# so a path containing a single quote would silently mangle the destination.
# Checked at make level: by the time the shell sees it, the quoting is broken.
QUOTE := '
CHECK_QUOTES = $(if $(findstring $(QUOTE),$(CURDIR)$(PREFIX)$(SHARE_DIR)$(ZSH_COMPLETION_DIR)),\
  $(error Paths containing a single quote are not supported: $(CURDIR) $(PREFIX) $(SHARE_DIR) $(ZSH_COMPLETION_DIR)))

# Shell snippet: request macOS admin (Authorization Services), else print fallback.
# Expects $$cmd (POSIX command string, absolute paths, single-quoted arguments).
# Bypasses sudoers whitelist.
OSASCRIPT_OR_DIE = \
	echo "Requesting administrator privileges..."; \
	quoted=$$(printf '%s' "$$cmd" | sed 's/\\/\\\\/g; s/"/\\"/g'); \
	if command -v osascript >/dev/null 2>&1 && osascript -e "do shell script \"$$quoted\" with administrator privileges"; then \
	  :; \
	else \
	  echo "Error: could not modify $$PRE (privilege elevation failed)." >&2; \
	  echo "Try:  make install PREFIX=\"\$$(brew --prefix)/bin\"" >&2; \
	  echo "  or: brew install --formula ./Formula/tm-exclusions.rb" >&2; \
	  exit 1; \
	fi

# Auto-bootstrap the versioned hooks path on every `make` invocation so the
# local Conventional Commit hooks are active without requiring manual setup.
# A different local core.hooksPath is reported (stderr) before being replaced;
# only the repository-local config is read and written, never the global one.
# Opt out of this bootstrap with TM_EXCLUSIONS_NO_HOOKS=1 (explicit `make setup`
# still installs the hooks).
ifndef TM_EXCLUSIONS_NO_HOOKS
_ := $(shell prev="$$(git config --local --get core.hooksPath 2>/dev/null)"; \
  if [ -n "$$prev" ] && [ "$$prev" != ".githooks" ]; then \
    echo "make: core.hooksPath was '$$prev'; switching to .githooks (restore: git config core.hooksPath '$$prev')." >&2; \
  fi; \
  git config core.hooksPath .githooks 2>/dev/null)
endif

setup: ## Explicitly install local Git hooks (also runs automatically on any 'make' invocation)
	@git config core.hooksPath .githooks
	@set -e; \
	HOOKS_DIR=$$(git rev-parse --git-common-dir)/hooks; \
	mkdir -p "$$HOOKS_DIR"; \
	install -m 755 .githooks/commit-msg-fallback "$$HOOKS_DIR/commit-msg"; \
	install -m 755 .githooks/prepare-commit-msg-fallback "$$HOOKS_DIR/prepare-commit-msg"; \
	install -m 755 .githooks/post-checkout-fallback "$$HOOKS_DIR/post-checkout"; \
	install -m 755 .githooks/post-merge-fallback "$$HOOKS_DIR/post-merge"
	@echo "Git hooks installed (pre-commit, commit-msg, prepare-commit-msg, post-checkout, post-merge). Conventional Commits are enforced and staged .sh/.conf files are checked on every commit (skip once: git commit --no-verify; note: any later 'make' re-enables core.hooksPath unless TM_EXCLUSIONS_NO_HOOKS=1 is exported — see CONTRIBUTING.md)."

check-hooks: ## Verify that the local Git hooks are active; exit 1 if not
	@HOOKS_PATH=$$(git config core.hooksPath 2>/dev/null); \
	if [ "$$HOOKS_PATH" = ".githooks" ]; then \
	  echo "Git hooks are active (core.hooksPath = .githooks)."; \
	else \
	  echo "Git hooks are NOT active. Run 'make setup' or 'make install' to install them." >&2; \
	  exit 1; \
	fi

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

version: ## Print the current tm-exclusions version
	@version="$$(sed -n 's/^readonly VERSION="\([^"]*\)"/\1/p' $(SCRIPT))"; \
	  test -n "$$version" || { echo "Error: could not determine version from $(SCRIPT)." >&2; exit 1; }; \
	  printf '%s\n' "$$version"

# Reference runtime and measurement procedure: CONTRIBUTING.md, “Timing the tests”.
test: ## Run all test suites
	@echo "Running smoke tests..."
	@$(TEST_BASH) tests/smoke.bats-like.sh
	@$(TEST_BASH) tests/test_safety.sh
	@echo "Running release logic tests..."
	@$(TEST_BASH) tests/test_release_logic.sh
	@echo "Running config validator tests..."
	@$(TEST_BASH) tests/test_check_conf.sh
	@echo "Running locale parity checker tests..."
	@$(TEST_BASH) tests/test_check_i18n.sh
	@echo "Running website build tests..."
	@$(TEST_BASH) tests/test_site_build.sh
	@echo "Running test shim security tests..."
	@$(TEST_BASH) tests/test_shim_security.sh
	@echo "Running category section tests..."
	@$(TEST_BASH) tests/test_categories.sh
	@echo "Running single-find scan tests..."
	@$(TEST_BASH) tests/test_scan_single_find.sh
	@echo "Running scan pruning tests..."
	@$(TEST_BASH) tests/test_scan_pruning.sh
	@echo "Running test-summary runner tests..."
	@$(TEST_BASH) tests/test_summary.sh
	@echo "Running apps inventory tests..."
	@$(TEST_BASH) tests/test_apps_inventory.sh
	@echo "Running PATH tools inventory tests..."
	@$(TEST_BASH) tests/test_path_inventory.sh
	@echo "Running Brewfile export tests..."
	@$(TEST_BASH) tests/test_export_brewfile.sh
	@echo "Running report archive tests..."
	@$(TEST_BASH) tests/test_report_archive.sh
	@echo "Running pre-commit hook tests..."
	@$(TEST_BASH) tests/test_pre_commit.sh
	@echo "Running end-of-run banner tests..."
	@$(TEST_BASH) tests/test_end_banner.sh
	@echo "Running add-category scaffolding tests..."
	@$(TEST_BASH) tests/test_add_category.sh
	@echo "Running loader guard tests..."
	@$(TEST_BASH) tests/test_loader_guard.sh
	@echo "Running temporary-file signal window tests..."
	@$(TEST_BASH) tests/test_tmp_signal.sh
	@echo "Running optional tmux interface tests..."
	@$(TEST_BASH) tests/test_tmux_ui.sh
	@$(TEST_BASH) tests/test_status_prefetch.sh
	@echo "Running trace tests..."
	@$(TEST_BASH) tests/test_trace.sh
	@echo "Running home edge case tests..."
	@$(TEST_BASH) tests/test_home_edge_cases.sh
	@echo "Running uninstall edge case tests..."
	@$(TEST_BASH) tests/test_uninstall_edges.sh
	@echo "Running version display tests..."
	@$(TEST_BASH) tests/test_version_display.sh
	@$(TEST_BASH) tests/test_label_rules.sh
	@$(TEST_BASH) tests/test_zsh_completion.sh
	@echo "Running admin dialog tests..."
	@$(TEST_BASH) tests/test_admin_dialog.sh

test-summary: ## Run all test suites quietly; print totals and only the failures (nonzero on failure)
	@$(TEST_BASH) scripts/test-summary.sh

check-conf: ## Validate the syntax of the repository config/*.conf files
	@$(TEST_BASH) scripts/check-conf.sh

check-i18n: ## Verify locales/en.sh and locales/fr.sh define the same MSG_* keys
	@$(TEST_BASH) scripts/check-i18n.sh

check-site: ## Verify the website language files define the same keys and the site builds
	@$(TEST_BASH) scripts/build-site.sh --check

lint: ## Run ShellCheck on all shell scripts and syntax-check locale tables
	@if ! command -v shellcheck >/dev/null 2>&1; then \
	  echo "Error: shellcheck is not installed." >&2; \
	  echo "Install it with: brew install shellcheck" >&2; \
	  echo "Or see https://github.com/koalaman/shellcheck#installing" >&2; \
	  exit 1; \
	fi
	@echo "Running ShellCheck $$(shellcheck --version | awk '/^version:/{print $$2}')..."
	@shellcheck -x -s bash $(SCRIPT)
	@shellcheck -x -s bash tests/test_helpers.sh
	@shellcheck -x -s bash tests/test_safety.sh
	@shellcheck -x -s bash tests/smoke.bats-like.sh
	@shellcheck -x -s bash tests/test_release_logic.sh
	@for f in locales/*.sh; do $(TEST_BASH) -n "$$f" || exit 1; done
	@shellcheck -x -s sh .githooks/post-checkout
	@shellcheck -x -s sh .githooks/post-checkout-fallback
	@shellcheck -x -s sh .githooks/post-merge
	@shellcheck -x -s sh .githooks/post-merge-fallback
	@shellcheck -x -s sh .githooks/prune-gone-branches.sh
	@shellcheck -x -s bash scripts/check-auto-patch.sh
	@shellcheck -x -s bash scripts/check-conf.sh
	@shellcheck -x -s bash tests/test_check_conf.sh
	@shellcheck -x -s bash scripts/check-i18n.sh
	@shellcheck -x -s bash tests/test_check_i18n.sh
	@shellcheck -x -s bash scripts/build-site.sh
	@shellcheck -x -s bash tests/test_site_build.sh
	@shellcheck -x -s bash tests/test_categories.sh
	@shellcheck -x -s bash tests/test_scan_single_find.sh
	@shellcheck -x -s bash tests/test_scan_pruning.sh
	@shellcheck -x -s bash tests/test_label_rules.sh
	@shellcheck -x -s bash tests/test_zsh_completion.sh
	@shellcheck -x -s bash tests/test_admin_dialog.sh
	@shellcheck -x -s bash scripts/measure-scan.sh
	@shellcheck -x -s bash tests/test_summary.sh
	@shellcheck -x -s bash tests/test_apps_inventory.sh
	@shellcheck -x -s bash tests/test_path_inventory.sh
	@shellcheck -x -s bash tests/test_export_brewfile.sh
	@shellcheck -x -s bash scripts/test-summary.sh
	@shellcheck -x -s bash .githooks/pre-commit
	@shellcheck -x -s bash tests/test_pre_commit.sh
	@shellcheck -x -s bash tests/test_end_banner.sh
	@shellcheck -x -s bash scripts/add-category.sh
	@shellcheck -x -s bash tests/test_add_category.sh
	@shellcheck -x -s bash tests/test_loader_guard.sh
	@shellcheck -x -s bash tests/test_tmp_signal.sh
	@shellcheck -x -s bash tests/test_tmux_ui.sh
	@shellcheck -x -s bash tests/test_status_prefetch.sh
	@shellcheck -x -s bash scripts/test-shim.sh
	@shellcheck -x -s bash tests/test_shim_security.sh
	@shellcheck -x -s bash tests/test_trace.sh
	@shellcheck -x -s bash tests/test_uninstall_edges.sh
	@shellcheck -x -s bash docs/demo/generate.sh
	@shellcheck -x -s bash docs/demo/setup-sandbox.sh
	@shellcheck -x -s bash docs/demo/generate-social-preview.sh
	@echo "ShellCheck passed."

# Markdown files checked by markdownlint-cli2 (via .markdownlint-cli2.jsonc)
# and by lychee (via lychee.toml). Globs are passed quoted so lychee expands them.
MARKDOWN_LINK_INPUTS = README.md CONTRIBUTING.md MAINTAINERS.md SECURITY.md CODE_OF_CONDUCT.md AGENTS.md CLAUDE.md CHANGELOG.md '.github/**/*.md' 'docs/**/*.md'

lint-workflows: ## Lint GitHub Actions workflows with actionlint
	@if ! command -v actionlint >/dev/null 2>&1; then \
	  echo "Error: actionlint is not installed." >&2; \
	  echo "Install it with: brew install actionlint" >&2; \
	  echo "Or see https://github.com/rhysd/actionlint#download" >&2; \
	  exit 1; \
	fi
	@echo "Running actionlint..."
	@actionlint
	@echo "actionlint passed."

lint-docs: ## Lint Markdown files with markdownlint-cli2
	@if ! command -v markdownlint-cli2 >/dev/null 2>&1; then \
	  echo "Error: markdownlint-cli2 is not installed." >&2; \
	  echo "Install it with: brew install markdownlint-cli2" >&2; \
	  echo "Or: npm install -g markdownlint-cli2@0.24.2" >&2; \
	  echo "Or see https://github.com/DavidAnson/markdownlint-cli2#install" >&2; \
	  exit 1; \
	fi
	@echo "Running markdownlint-cli2..."
	@markdownlint-cli2
	@echo "markdownlint-cli2 passed."

check-links: ## Check Markdown links with lychee (network; not part of make check)
	@if ! command -v lychee >/dev/null 2>&1; then \
	  echo "Error: lychee is not installed." >&2; \
	  echo "Install it with: brew install lychee" >&2; \
	  echo "Or see https://github.com/lycheeverse/lychee#installation" >&2; \
	  exit 1; \
	fi
	@if [ -z "$$GITHUB_TOKEN" ] && command -v gh >/dev/null 2>&1; then \
	  GITHUB_TOKEN=$$(gh auth token 2>/dev/null) || true; \
	  export GITHUB_TOKEN; \
	fi; \
	echo "Checking Markdown links with lychee..."; \
	lychee --cache --max-cache-age 7d $(MARKDOWN_LINK_INPUTS); \
	echo "lychee passed."

install: setup ## Install tm-exclusions to PREFIX (Homebrew bin if writable, else /usr/local/bin)
	@echo "Installing $(INSTALL_NAME) to $(PREFIX)..."
	@$(CHECK_QUOTES)CUR='$(CURDIR)'; PRE='$(PREFIX)'; SHR='$(SHARE_DIR)'; ZSH_DIR='$(ZSH_COMPLETION_DIR)'; \
	cmd="$(INSTALL_BIN) -d '$$SHR' '$$SHR/locales' '$$PRE' '$$ZSH_DIR' && $(INSTALL_BIN) -m 755 '$$CUR/$(SCRIPT)' '$$PRE/$(INSTALL_NAME)' && $(INSTALL_BIN) -m 644 '$$CUR/config/default.conf' '$$SHR/default.conf' && $(INSTALL_BIN) -m 644 '$$CUR/config/extra-prunes.example.conf' '$$SHR/extra-prunes.example.conf' && $(INSTALL_BIN) -m 644 '$$CUR'/locales/*.sh '$$SHR/locales/' && $(INSTALL_BIN) -m 644 '$$CUR/completions/$(ZSH_COMPLETION)' '$$ZSH_DIR/$(ZSH_COMPLETION)'"; \
	if [ -z "$(SUDO)" ]; then \
	  $(INSTALL_BIN) -d "$$SHR" "$$SHR/locales" "$$PRE" "$$ZSH_DIR" \
	  && $(INSTALL_BIN) -m 755 "$$CUR/$(SCRIPT)" "$$PRE/$(INSTALL_NAME)" \
	  && $(INSTALL_BIN) -m 644 "$$CUR/config/default.conf" "$$SHR/default.conf" \
	  && $(INSTALL_BIN) -m 644 "$$CUR/config/extra-prunes.example.conf" "$$SHR/extra-prunes.example.conf" \
	  && $(INSTALL_BIN) -m 644 "$$CUR"/locales/*.sh "$$SHR/locales/" \
	  && $(INSTALL_BIN) -m 644 "$$CUR/completions/$(ZSH_COMPLETION)" "$$ZSH_DIR/$(ZSH_COMPLETION)"; \
	elif $(SUDO) $(INSTALL_BIN) -d "$$SHR" "$$SHR/locales" "$$PRE" "$$ZSH_DIR" \
	  && $(SUDO) $(INSTALL_BIN) -m 755 "$$CUR/$(SCRIPT)" "$$PRE/$(INSTALL_NAME)" \
	  && $(SUDO) $(INSTALL_BIN) -m 644 "$$CUR/config/default.conf" "$$SHR/default.conf" \
	  && $(SUDO) $(INSTALL_BIN) -m 644 "$$CUR/config/extra-prunes.example.conf" "$$SHR/extra-prunes.example.conf" \
	  && $(SUDO) $(INSTALL_BIN) -m 644 "$$CUR"/locales/*.sh "$$SHR/locales/" \
	  && $(SUDO) $(INSTALL_BIN) -m 644 "$$CUR/completions/$(ZSH_COMPLETION)" "$$ZSH_DIR/$(ZSH_COMPLETION)"; then \
	  :; \
	else \
	  $(OSASCRIPT_OR_DIE); \
	fi
	@echo "Installed. Run '$(INSTALL_NAME) --help' to get started."

uninstall: ## Remove tm-exclusions from PREFIX
	@$(CHECK_QUOTES)PRE='$(PREFIX)'; SHR='$(SHARE_DIR)'; ZSH_DIR='$(ZSH_COMPLETION_DIR)'; \
	if [ ! -f "$$PRE/$(INSTALL_NAME)" ] && [ ! -f "$$SHR/default.conf" ] && [ ! -e "$$ZSH_DIR/$(ZSH_COMPLETION)" ] && [ ! -L "$$ZSH_DIR/$(ZSH_COMPLETION)" ]; then \
	  echo "$(INSTALL_NAME) is not installed. Nothing to remove."; \
	else \
	  echo "Removing $(INSTALL_NAME) from $$PRE..."; \
	  cmd="$(RM_BIN) -f '$$PRE/$(INSTALL_NAME)' '$$SHR/default.conf' '$$SHR/extra-prunes.example.conf' '$$SHR/locales/'*.sh '$$ZSH_DIR/$(ZSH_COMPLETION)' || exit \$$?; if [ -d '$$SHR/locales' ]; then $(RMDIR_BIN) '$$SHR/locales' 2>/dev/null || true; fi; if [ -d '$$SHR' ]; then $(RMDIR_BIN) '$$SHR' 2>/dev/null || true; fi"; \
	  if [ -z "$(SUDO)" ]; then \
	    $(RM_BIN) -f "$$PRE/$(INSTALL_NAME)" "$$SHR/default.conf" "$$SHR/extra-prunes.example.conf" "$$SHR/locales/"*.sh "$$ZSH_DIR/$(ZSH_COMPLETION)" || exit $$?; \
	    if [ -d "$$SHR/locales" ]; then $(RMDIR_BIN) "$$SHR/locales" 2>/dev/null || true; fi; \
	    if [ -d "$$SHR" ]; then $(RMDIR_BIN) "$$SHR" 2>/dev/null || true; fi; \
	  elif $(SUDO) $(RM_BIN) -f "$$PRE/$(INSTALL_NAME)" "$$SHR/default.conf" "$$SHR/extra-prunes.example.conf" "$$SHR/locales/"*.sh "$$ZSH_DIR/$(ZSH_COMPLETION)"; then \
	    if [ -d "$$SHR/locales" ]; then $(SUDO) $(RMDIR_BIN) "$$SHR/locales" 2>/dev/null || true; fi; \
	    if [ -d "$$SHR" ]; then $(SUDO) $(RMDIR_BIN) "$$SHR" 2>/dev/null || true; fi; \
	  else \
	    $(OSASCRIPT_OR_DIE); \
	  fi; \
	  echo "Removed."; \
	fi

check: lint check-conf check-i18n check-site test ## Run all checks (lint + config validation + locale parity + website texts + test)

release: ## Cut a release PR — make release VERSION=x.y.z  (run make tag after merge)
	@test -n "$(VERSION)" || { echo "Usage: make release VERSION=x.y.z" >&2; exit 1; }
	@echo "$(VERSION)" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$$' || \
	  { echo "Error: VERSION must match X.Y.Z (got: $(VERSION))." >&2; exit 1; }
	@command -v gh >/dev/null 2>&1 || { \
	  echo "Error: gh CLI not installed." >&2; \
	  echo "Install it with: brew install gh" >&2; \
	  echo "Or see https://cli.github.com/" >&2; \
	  exit 1; \
	}
	@git diff --quiet && git diff --cached --quiet || \
	  { echo "Error: uncommitted changes — commit or stash first." >&2; exit 1; }
	@git fetch origin $(BASE_BRANCH)
	@if git show-ref --verify --quiet refs/heads/release/v$(VERSION) || \
	    git ls-remote --exit-code --heads origin "release/v$(VERSION)" >/dev/null 2>&1; then \
	  echo "Error: branch release/v$(VERSION) already exists (locally or on origin)." >&2; \
	  exit 1; \
	fi
	@grep -q '^## Unreleased$$' CHANGELOG.md || \
	  { echo "Error: CHANGELOG.md is missing a '## Unreleased' section to roll into v$(VERSION)." >&2; exit 1; }
	@unreleased_content="$$(awk '/^## Unreleased$$/{found=1; next} found && /^## /{found=0} found && NF{print}' CHANGELOG.md)"; \
	  test -n "$$unreleased_content" || { \
	    echo "Error: '## Unreleased' section in CHANGELOG.md is empty. Add release notes before cutting a release." >&2; \
	    exit 1; \
	  }
	@signing_key="$$(git config --get user.signingkey)"; \
	  test -n "$$signing_key" || { \
	    echo "Error: user.signingkey is empty or unset — the release commit must be signed (GitHub rejects unsigned commits)." >&2; \
	    echo "Configure with: git config --global user.signingkey <KEYID>" >&2; \
	    exit 1; \
	  }
	@$(MAKE) check
	@git checkout -b release/v$(VERSION) origin/$(BASE_BRANCH)
	@current_version="$$(sed -n 's/^readonly VERSION="\([^"]*\)"/\1/p' $(SCRIPT))"; \
	  test -n "$$current_version" || { echo "Error: could not determine current version from $(SCRIPT)." >&2; exit 1; }; \
	  tmp_file="$$(mktemp)"; \
	  sed 's|^readonly VERSION=".*"|readonly VERSION="$(VERSION)"|' $(SCRIPT) > "$$tmp_file" && mv "$$tmp_file" $(SCRIPT)
# Formula/tm-exclusions.rb is deliberately left alone: its url/sha256 can only be
# updated once the tag exists, so bumping version alone would make the local formula
# install the previous tarball under the new version (see docs/PACKAGING.md).
	@tmp_file="$$(mktemp)"; \
	  awk '/^## Unreleased$$/{print; print ""; print "## v$(VERSION)"; next}1' CHANGELOG.md > "$$tmp_file" && mv "$$tmp_file" CHANGELOG.md
	@git add $(SCRIPT) CHANGELOG.md
	@git commit -S -m "🔖 chore(release): bump to v$(VERSION)"
	@git push -u origin release/v$(VERSION)
	@pr_body="$$(printf 'Release v%s.\n\n### Changelog\n\n%s\n\n---\nAfter merge, push the tag to trigger the GitHub release workflow:\n```\nmake tag VERSION=%s\n```\n' "$(VERSION)" "$$(awk '/^## v$(VERSION)$$/{found=1; next} found && /^## /{found=0} found && NF{print}' CHANGELOG.md)" "$(VERSION)")"; \
	  printf '%s\n' "$$pr_body" | gh pr create --title "🔖 chore(release): v$(VERSION)" --body-file - --base $(BASE_BRANCH)

auto-patch: ## Check or execute auto-patch PR after >=5 PRs (use DRY_RUN=1 for test only)
	@if [ "$$(echo "$${DRY_RUN:-0}")" = "1" ]; then \
	  bash scripts/check-auto-patch.sh --dry-run; \
	else \
	  bash scripts/check-auto-patch.sh; \
	fi

tag: ## Push the signed release tag after the release PR is merged — make tag VERSION=x.y.z
	@test -n "$(VERSION)" || { echo "Usage: make tag VERSION=x.y.z" >&2; exit 1; }
	@echo "$(VERSION)" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$$' || \
	  { echo "Error: VERSION must match X.Y.Z (got: $(VERSION))." >&2; exit 1; }
	@signing_key="$$(git config --get user.signingkey)"; \
	  test -n "$$signing_key" || { \
	    echo "Error: user.signingkey is empty or unset — required for signed tags (the 'tag' ruleset enforces signatures)." >&2; \
	    echo "Configure with: git config --global user.signingkey <KEYID>" >&2; \
	    exit 1; \
	  }
	@git fetch origin
	@if git rev-parse --verify --quiet "v$(VERSION)" >/dev/null || \
	    git ls-remote --exit-code --tags origin "v$(VERSION)" >/dev/null 2>&1; then \
	  echo "Error: tag v$(VERSION) already exists (locally or on origin)." >&2; \
	  exit 1; \
	fi
	@base_version="$$(git show "origin/$(BASE_BRANCH):$(SCRIPT)" | sed -n 's/^readonly VERSION="\([^"]*\)"/\1/p')"; \
	  if [ "$$base_version" != "$(VERSION)" ]; then \
	    echo "Error: $(SCRIPT) on origin/$(BASE_BRANCH) has VERSION=\"$$base_version\", expected \"$(VERSION)\"." >&2; \
	    echo "Make sure 'make release VERSION=$(VERSION)' was merged before tagging." >&2; \
	    exit 1; \
	  fi
	@git tag -s v$(VERSION) origin/$(BASE_BRANCH) -m "Release v$(VERSION)"
	@git push origin v$(VERSION)
