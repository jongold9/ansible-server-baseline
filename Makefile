.PHONY: test

test: ## Lint, then run the playbooks against containers. Needs only Docker
	./tests/run.sh
