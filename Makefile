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
	docker run --rm -i hadolint/hadolint:v2.14.0 hadolint - < Dockerfile

# -------------------------------------------------------------- local runtime
.PHONY: up
up: ## Start the app with docker compose
	docker compose up -d --build

.PHONY: down
down: ## Stop everything started by docker compose
	docker compose down
