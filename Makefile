SCRIPTS_DIRECTORY ?= $(abspath $(CURDIR)/../scripts)

.PHONY: setup help deps test test-schemas test-stores test-nats test-integration test-full dialyzer coverage check format clean release publish-release setup-hooks setup-db reset-db logs status push-and-publish ingestion-progress ingestion-refresh ingestion-status ingestion-watch compile sync-release-version article-plan


##@ Setup commands
setup: init deps setup-hooks setup-db ## Set up project (deps.get + install git hooks + setup database)
	@echo "Setup complete!"

setup-db: ## Create and migrate database
	@echo "Setting up database..."
	@MIX_ENV=test $(MIX) ecto.create || true
	@MIX_ENV=test $(MIX) ecto.migrate
	@echo "Database ready"

reset-db: ## Drop and recreate database
	@echo "Resetting database..."
	@MIX_ENV=test $(MIX) ecto.drop || true
	@MIX_ENV=test $(MIX) ecto.create
	@MIX_ENV=test $(MIX) ecto.migrate
	@echo "Database reset"

init:
	@if [ ! -d .git ]; then git init; fi

_compile-impl:
	@LOG_FILE="/tmp/compile-docs-$$(date +%s).log"; \
	echo "Compiling docs and logging to $$LOG_FILE..."; \
	set -o pipefail; \
	$(MIX) compile 2>&1 | tee "$$LOG_FILE"; \
	rc=$$?; \
	echo "✓ Compilation log: $$LOG_FILE"; \
	exit $$rc

deps:
	$(MIX) deps.get

##@ Development commands
test: ## Run all tests (excludes integration)
	$(MIX) test

test-schemas: ## Run schema tests only
	$(MIX) test --only schemas --trace

test-stores: ## Run store tests only
	$(MIX) test --only stores --trace

test-nats: ## Run NATS tests only
	$(MIX) test --only nats --trace

test-integration:
	$(MIX) test --include integration --trace

test-full: ## Run all tests including integration
	$(MIX) test --include integration --include nats_live --trace

dialyzer: deps ## Run static analysis
	$(MIX) dialyzer

coverage: ## Run tests with coverage
	$(MIX) coveralls

check: test credo ## Run all checks (test, credo, dialyzer)
	@echo "All checks passed!"

format: ## Format Elixir code
	$(MIX) format

clean: ## Clean build artifacts
	$(MIX) clean
	rm -rf _build cover

##@ Release commands
release: check ## Build OTP release locally
	@echo "Building OTP release..."
	rm -rf _build/prod/rel/internal_docs_bot
	MIX_ENV=prod $(MIX) release
	@echo "Release built: _build/prod/rel/internal_docs_bot/"

publish-release: release ## Build, package, and publish to GitHub
	@set -e; \
	VERSION=$$(sed -n 's/^[[:space:]]*version:[[:space:]]*"\([^"]*\)".*/\1/p' mix.exs | head -n 1); \
	if [ -z "$$VERSION" ]; then \
		echo "Failed to resolve version from mix.exs"; \
		exit 1; \
	fi; \
	TARBALL=internal_docs_bot-$$VERSION.tar.gz; \
	echo "Version: $$VERSION"; \
	echo "Creating release tarball..."; \
	tar -czf "$$TARBALL" -C _build/prod/rel internal_docs_bot/; \
	echo "✓ Tarball created: $$TARBALL"; \
	echo ""; \
	echo "Creating GitHub release v$$VERSION..."; \
	if gh release view "v$$VERSION" >/dev/null 2>&1; then \
		gh release upload "v$$VERSION" "$$TARBALL" --clobber; \
	else \
		gh release create "v$$VERSION" "$$TARBALL" \
			--title "Release v$$VERSION" \
			--notes "Internal Docs Bot Elixir release v$$VERSION." \
			--draft=false; \
	fi; \
	echo "✓ Release published to GitHub"; \
	echo "" 

	@$(MAKE) publish-deploy-event TARGET=air
push-and-publish:
	@git push && $(MAKE) publish-release

##@ Operations
logs: ## Tail server log
	@$(SCRIPTS_DIRECTORY)/tail_bot_log.sh

status: ## Check if bot is running
	@ps aux | grep beam | grep internal_docs | grep -v grep || echo "Bot not running"

##@ Ingestion & Document Management
ingestion-progress: ## Show document embedding progress
	@$(MIX) run scripts/ingestion_progress.exs

ingestion-status: ## List configured doc sources and chunk counts
	@$(MIX) run scripts/ingestion_status.exs

ingestion-refresh: ## Manually trigger document re-fetch and indexing
	@$(MIX) run scripts/ingestion_refresh.exs

ARTICLE_STREAMS ?= rss_ai_stream rss_macro_stream rss_engineering_stream rss_local_stream rss_gaming_stream
ARTICLE_PLAN_DIR := $(or $(TMPDIR),/tmp)/article-plan

article-plan: ## Dry-run one 30-min article fetch batch from the RSS streams; fetches no article — (STREAMS="rss_ai_stream ..." RESOLVE=1 HEADs the picks, PER_HOST=5 PER_BATCH=60 TITLE_ONLY=host,host) — SAMPLE=20 also GETs 20 picks (one per host, robots.txt first) and reports full/partial/failed; stores nothing
	@mkdir -p "$(ARTICLE_PLAN_DIR)"; files=""; \
	for s in $(or $(STREAMS),$(ARTICLE_STREAMS)); do \
		f="$(ARTICLE_PLAN_DIR)/$$s.json"; \
		if (cd .. && $(MAKE) -s blackboard THEORY=$$s RAW=1) > "$$f" 2>/dev/null && grep -q '"evidence"' "$$f"; then \
			files="$$files $$f"; \
		else echo "⚠️  $$s: no snapshot (bridge slow, or no such stream) — left out of the plan"; fi; \
	done; \
	[ -n "$$files" ] || { echo "❌ no stream snapshot could be read"; exit 1; }; \
	$(MIX) articles.plan $$files \
		$(if $(RESOLVE),--resolve) \
		$(if $(SAMPLE),--sample $(SAMPLE)) \
		$(if $(PER_HOST),--per-host $(PER_HOST)) \
		$(if $(PER_BATCH),--per-batch $(PER_BATCH)) \
		$(if $(GAP_MS),--gap-ms $(GAP_MS)) \
		$(if $(TITLE_ONLY),--title-only $(TITLE_ONLY))

ingestion-watch: ## Watch ingestion activity (tail logs)
	@echo "👀 Watching ingestion activity (Ctrl+C to stop)..."
	@echo ""
	@tail -f /var/log/bot_army/internal_docs.log 2>/dev/null | grep -E "\[Poller\]|\[Chunker\]|\[EmbedWorker\]|chunk|embed|Fetching|Published" || echo "Log file not found"


# Shared targets (push, credo, pre-push-cleanup, bump-version, git-push).
# Defined once in bot_army_infra so they cannot drift per repo.
BOT_ARMY_COMMON_MK := $(abspath $(CURDIR)/../bot_army_infra/make/common.mk)
ifeq ($(wildcard $(BOT_ARMY_COMMON_MK)),)
$(warning bot_army_infra not found at $(BOT_ARMY_COMMON_MK) - shared targets unavailable)
else
include $(BOT_ARMY_COMMON_MK)
endif
HELP_TITLE := Internal Docs Bot
