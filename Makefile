SCRIPTS_DIRECTORY ?= $(abspath $(CURDIR)/../scripts)

.PHONY: setup help deps test test-schemas test-stores test-nats test-integration test-full dialyzer coverage check format clean release publish-release setup-hooks setup-db reset-db logs status push-and-publish ingestion-progress ingestion-refresh ingestion-status ingestion-watch compile sync-release-version article-plan

help:
	@echo "Internal Docs Bot"
	@echo ""
	@echo "Setup commands:"
	@echo "  make setup           - Set up project (deps.get + install git hooks + setup database)"
	@echo "  make setup-hooks     - Install git hooks for pre-push validation"
	@echo "  make setup-db        - Create and migrate database"
	@echo "  make reset-db        - Drop and recreate database"
	@echo ""
	@echo "Development commands:"
	@echo "  make test            - Run all tests (excludes integration)"
	@echo "  make test-schemas    - Run schema tests only"
	@echo "  make test-stores     - Run store tests only"
	@echo "  make test-nats       - Run NATS tests only"
	@echo "  make test-integration- Run integration tests (requires DB)"
	@echo "  make test-full       - Run all tests including integration"
	@echo "  make credo           - Run linter"
	@echo "  make dialyzer        - Run static analysis"
	@echo "  make coverage        - Run tests with coverage"
	@echo "  make check           - Run all checks (test, credo, dialyzer)"
	@echo "  make format          - Format Elixir code"
	@echo "  make clean           - Clean build artifacts"
	@echo ""
	@echo "Operations:"
	@echo "  make logs            - Tail server log"
	@echo "  make status          - Check if bot is running"
	@echo ""
	@echo "Ingestion & Document Management:"
	@echo "  make ingestion-progress  - Show document embedding progress"
	@echo "  make ingestion-status    - List configured doc sources and chunk counts"
	@echo "  make ingestion-refresh   - Manually trigger document re-fetch and indexing"
	@echo "  make ingestion-watch     - Watch ingestion activity (tail logs)"
	@echo "  make article-plan        - Dry-run one 30-min article fetch batch from the RSS streams; fetches no article"
	@echo "                             (STREAMS=\"rss_ai_stream ...\" RESOLVE=1 HEADs the picks, PER_HOST=5 PER_BATCH=60 TITLE_ONLY=host,host)"
	@echo "                             SAMPLE=20 also GETs 20 picks (one per host, robots.txt first) and reports full/partial/failed; stores nothing"
	@echo ""
	@echo "Release commands:"
	@echo "  make release         - Build OTP release locally"
	@echo "  make publish-release - Build, package, and publish to GitHub"
	@echo ""

setup: init deps setup-hooks setup-db
	@echo "Setup complete!"

setup-db:
	@echo "Setting up database..."
	@MIX_ENV=test $(MIX) ecto.create || true
	@MIX_ENV=test $(MIX) ecto.migrate
	@echo "Database ready"

reset-db:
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

test:
	$(MIX) test

test-schemas:
	$(MIX) test --only schemas --trace

test-stores:
	$(MIX) test --only stores --trace

test-nats:
	$(MIX) test --only nats --trace

test-integration:
	$(MIX) test --include integration --trace

test-full:
	$(MIX) test --include integration --include nats_live --trace

dialyzer: deps
	$(MIX) dialyzer

coverage:
	$(MIX) coveralls

check: test credo
	@echo "All checks passed!"

format:
	$(MIX) format

clean:
	$(MIX) clean
	rm -rf _build cover

release: check
	@echo "Building OTP release..."
	rm -rf _build/prod/rel/internal_docs_bot
	MIX_ENV=prod $(MIX) release
	@echo "Release built: _build/prod/rel/internal_docs_bot/"

publish-release: release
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

logs:
	@$(SCRIPTS_DIRECTORY)/tail_bot_log.sh

status:
	@ps aux | grep beam | grep internal_docs | grep -v grep || echo "Bot not running"

ingestion-progress:
	@$(MIX) run scripts/ingestion_progress.exs

ingestion-status:
	@$(MIX) run scripts/ingestion_status.exs

ingestion-refresh:
	@$(MIX) run scripts/ingestion_refresh.exs

ARTICLE_STREAMS ?= rss_ai_stream rss_macro_stream rss_engineering_stream rss_local_stream rss_gaming_stream
ARTICLE_PLAN_DIR := $(or $(TMPDIR),/tmp)/article-plan

article-plan:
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

ingestion-watch:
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
