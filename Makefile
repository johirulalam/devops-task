# Developer entry points. Run `make help` for the list.
SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

IMAGE   ?= devops-task
COMMIT  ?= $(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)
VERSION ?= 0.0.0-$(COMMIT)
NOW     := $(shell date -u +%Y-%m-%dT%H:%M:%SZ)

.PHONY: help
help: ## Show this help
	@grep -hE '^[a-zA-Z0-9_-]+:.*## ' $(MAKEFILE_LIST) | sed -E 's/:.*## /\t/' | expand -t 22

# ---------------------------------------------------------------- application
.PHONY: test
test: ## Run unit tests with race detector and coverage
	cd app && go test -race -covermode=atomic -coverprofile=coverage.out ./... && go tool cover -func=coverage.out | tail -1

.PHONY: lint
lint: ## Run golangci-lint (pinned container)
	docker run --rm -v "$(CURDIR)/app":/src -w /src golangci/golangci-lint:v2.15.0 golangci-lint run ./...

.PHONY: image
image: ## Build the container image for the local platform
	docker build -t $(IMAGE):$(VERSION) --build-arg VERSION=$(VERSION) --build-arg COMMIT=$(COMMIT) --build-arg BUILD_DATE=$(NOW) .
	@docker image ls $(IMAGE):$(VERSION) --format 'Image size: {{.Size}}'

.PHONY: scan
scan: image ## Scan the image with Trivy (fails on CRITICAL)
	docker run --rm -v /var/run/docker.sock:/var/run/docker.sock aquasec/trivy:0.77.0 \
	  image --scanners vuln --severity CRITICAL --exit-code 1 $(IMAGE):$(VERSION)

.PHONY: hadolint
hadolint: ## Lint the Dockerfile
	docker run --rm -i hadolint/hadolint:v2.15.1 hadolint - < Dockerfile

.PHONY: shellcheck
shellcheck: ## Lint every tracked shell script
	docker run --rm -v "$(CURDIR)":/mnt -w /mnt koalaman/shellcheck:v0.12.0 --severity=style $$(git ls-files '*.sh')

# ------------------------------------------------------------------ terraform
TF_STACKS := bootstrap global app modules/app_server

.PHONY: tf-check
tf-check: ## terraform fmt + validate all stacks (no AWS credentials needed)
	terraform -chdir=terraform fmt -recursive -check -diff
	@for s in $(TF_STACKS); do echo "== $$s"; terraform -chdir=terraform/$$s init -backend=false -input=false >/dev/null && terraform -chdir=terraform/$$s validate || exit 1; done

.PHONY: tf-test
tf-test: ## Offline terraform tests for the app_server module
	terraform -chdir=terraform/modules/app_server init -backend=false -input=false >/dev/null
	terraform -chdir=terraform/modules/app_server test

.PHONY: tflint
tflint: ## tflint with the AWS ruleset
	docker run --rm -v "$(CURDIR)/terraform":/data -w /data --entrypoint sh ghcr.io/terraform-linters/tflint:v0.66.0 \
	  -c "tflint --init --config=/data/.tflint.hcl >/dev/null && tflint --recursive --config=/data/.tflint.hcl"

# ------------------------------------------------------------------ kubernetes
HELM_IMAGE := alpine/helm:4.3.2
HELM_RUN   := docker run --rm -v "$(CURDIR)":/w -w /w $(HELM_IMAGE)

.PHONY: helm-lint
helm-lint: ## Lint the Helm chart with the default, staging and production values
	$(HELM_RUN) lint charts/devops-task --strict --set metricsToken.value=local
	$(HELM_RUN) lint charts/devops-task --strict -f charts/devops-task/values-staging.yaml
	$(HELM_RUN) lint charts/devops-task --strict -f charts/devops-task/values-production.yaml

.PHONY: kind-up kind-helm kind-down
kind-up: ## Local kind cluster with the app deployed via Kustomize
	scripts/k8s/kind-up.sh

kind-helm: ## Local kind cluster with the app deployed via the Helm chart
	DEPLOY_WITH=helm scripts/k8s/kind-up.sh

kind-down: ## Delete the local kind cluster
	kind delete cluster --name devops-task

# -------------------------------------------------------------- local runtime
.PHONY: up
up: ## Start the app with docker compose
	docker compose up -d --build

.PHONY: down
down: ## Stop everything started by docker compose
	docker compose down

# --------------------------------------------------------------- observability
.PHONY: env
env: ## Create .env and git-ignored secret files (random Grafana password) if missing
	@test -f .env || { cp .env.example .env; echo "created .env"; }
	@grep -q '^DOCKER_GID=' .env || echo "DOCKER_GID=$$(stat -c %g /var/run/docker.sock)" >> .env
	@# Directory is private to you; files are world-readable *inside* it so the
	@# non-root Grafana/Alertmanager users can read their bind-mounted secret.
	@mkdir -p secrets && chmod 700 secrets
	@test -s secrets/grafana_admin_password || { \
	  head -c 18 /dev/urandom | base64 | tr -d '/+=\n' > secrets/grafana_admin_password; \
	  echo "created secrets/grafana_admin_password"; }
	@if [ -n "$${ALERT_DISCORD_WEBHOOK_URL:-}" ]; then \
	  printf '%s' "$${ALERT_DISCORD_WEBHOOK_URL}" > secrets/alert_webhook_url; \
	  echo "wrote secrets/alert_webhook_url (restart alertmanager to pick it up)"; \
	elif [ ! -f secrets/alert_webhook_url ]; then \
	  : > secrets/alert_webhook_url; \
	  echo "created empty secrets/alert_webhook_url (alerts are not delivered until it holds a Discord webhook URL)"; fi
	@chmod 644 secrets/grafana_admin_password secrets/alert_webhook_url

.PHONY: monitoring-up
monitoring-up: env ## Start the app + full observability stack
	docker compose --profile monitoring up -d --build

.PHONY: monitoring-down
monitoring-down: ## Stop the app and the observability stack
	docker compose --profile monitoring down

.PHONY: alert-test
alert-test: ## Send a test alert through Alertmanager to Discord (resolves after 3 minutes)
	docker compose --profile monitoring exec -T alertmanager amtool --alertmanager.url=http://localhost:9093 \
	  alert add 'alertname="AlertDeliveryTest"' 'severity="warning"' \
	  --annotation='summary="Test alert from make alert-test"' \
	  --annotation='description="Alertmanager can reach the webhook. This resolves by itself in 3 minutes."' \
	  --start="$$(date -u +%FT%TZ)" --end="$$(date -u -d '+3 min' +%FT%TZ)"
	@echo "sent; it shows up in Discord after the 30s group wait"

.PHONY: promtool
promtool: ## Check Prometheus config/rules and run the alert unit tests
	docker run --rm -v "$(CURDIR)/monitoring/prometheus":/etc/prometheus --entrypoint promtool prom/prometheus:v3.16.0 check config /etc/prometheus/prometheus.yml
	docker run --rm -v "$(CURDIR)/monitoring/prometheus":/etc/prometheus -w /etc/prometheus/tests --entrypoint promtool prom/prometheus:v3.16.0 test rules alerts_test.yml
