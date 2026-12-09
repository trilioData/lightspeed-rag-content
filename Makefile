# Default to CPU if not specified
FLAVOR ?= cpu

# Define behavior based on the flavor
ifeq ($(FLAVOR),cpu)
TORCH_GROUP := cpu
else ifeq ($(FLAVOR),gpu)
TORCH_GROUP := gpu
else
$(error Unsupported FLAVOR $(FLAVOR), must be 'cpu' or 'gpu')
endif

install-tools: ## Install required utilities/tools
	@command -v pdm > /dev/null || { echo >&2 "pdm is not installed. Installing..."; pip3.12 install --no-cache-dir --upgrade pip pdm; }

pdm-lock-check: ## Check that the pdm.lock file is in a good shape
	pdm lock --check --group cpu --lockfile pdm.lock.cpu
	pdm lock --check --group gpu --lockfile pdm.lock.gpu

install-deps: install-tools pdm-lock-check ## Install all required dependencies, according to pdm.lock
	pdm sync --group $(TORCH_GROUP) --lockfile pdm.lock.$(TORCH_GROUP)

install-deps-test: install-tools pdm-lock-check ## Install all required dev dependencies, according to pdm.lock
	pdm sync --dev --group $(TORCH_GROUP) --lockfile pdm.lock.$(TORCH_GROUP)

update-deps: ## Check pyproject.toml for changes, update the lock file if needed, then sync.
	pdm update --update-all --group $(TORCH_GROUP) --lockfile pdm.lock.$(TORCH_GROUP)
	pdm update --update-all --dev --group $(TORCH_GROUP) --lockfile pdm.lock.$(TORCH_GROUP)
	pdm export --group $(TORCH_GROUP) --lockfile pdm.lock.$(TORCH_GROUP) -o requirements.$(TORCH_GROUP).txt

check-types: ## Checks type hints in sources
	mypy --explicit-package-bases --disallow-untyped-calls --disallow-untyped-defs --disallow-incomplete-defs scripts

format: ## Format the code into unified format
	black scripts
	ruff check scripts --fix --per-file-ignores=scripts/*:S101

verify: ## Verify the code using various linters
	black --check scripts
	ruff check scripts --per-file-ignores=scripts/*:S101

update-docs: ## Update the plaintext OCP docs in ocp-product-docs-plaintext/
	@set -e && for OCP_VERSION in $$(ls -1 ocp-product-docs-plaintext); do \
		scripts/get_ocp_plaintext_docs.sh $$OCP_VERSION; \
	done
	scripts/get_runbooks.sh

update-model: ## Update the local copy of the embedding model
	@rm -rf ./embeddings_model
	@python scripts/download_embeddings_model.py -l ./embeddings_model -r sentence-transformers/all-mpnet-base-v2

# Pick the registry from the branch (Prow sets PULL_BASE_REF); fall back to the
# current git branch for local runs. release* -> quay.io/triliodata,
# feature* -> quay.io/triliovault, everything else (master/main) -> eu.gcr.io.
PULL_BASE_REF ?= $(shell git rev-parse --abbrev-ref HEAD)
REGISTRY ?= $(shell case "$(PULL_BASE_REF)" in \
	(release*) echo "quay.io/triliodata" ;; \
	(*) echo "eu.gcr.io/amazing-chalice-243510" ;; \
	esac)
IMAGE_NAME ?= tvk-lightspeed-rag-content
# Image tag applied to all built/pushed images, resolved automatically so Prow
# jobs (and local builds) never need to pass it (k8s-triliovault-style):
#   * an explicit IMAGE_TAG= / env value wins;
#   * else a semantic git tag when the current branch points at one;
#   * else the Prow job env — presubmit builds tag <PULL_PULL_SHA>, postsubmit
#     builds tag <PULL_BASE_REF>-<short PULL_BASE_SHA>;
#   * else the current branch name (local dev).
IMAGE_TAG ?= $(shell git rev-parse --abbrev-ref HEAD | grep $(shell git describe --tags --always --abbrev=0) | cut -d '-' -f2,3)

ifeq (,$(IMAGE_TAG))
ifeq ($(JOB_TYPE),presubmit)
IMAGE_TAG=${PULL_PULL_SHA}
else
IMAGE_TAG=$(shell git rev-parse --abbrev-ref HEAD )
endif
endif

# Identify the internal release with the alpha/beta/rc tags
ISRC ?= $(shell git describe --tags --match=$(IMAGE_TAG) --exclude=*-alpha* --exclude=*-beta* --abbrev=0 2> /dev/null)
EXTERNAL ?= $(shell git describe --tags --match=$(IMAGE_TAG) --exclude=*-alpha* --exclude=*-rc* --exclude=*-beta* --abbrev=0 2> /dev/null)

ifeq ($(ISRC),$(IMAGE_TAG))
 REGISTRY=quay.io/triliovault
endif

ifeq ($(EXTERNAL),$(IMAGE_TAG))
 REGISTRY=quay.io/triliodata
endif

ifneq (,$(filter release-%,$(PULL_BASE_REF)))
ifneq ($(ISRC),$(IMAGE_TAG))
ifneq ($(EXTERNAL),$(IMAGE_TAG))
NOT_RELEASE_BUILD = true
endif
endif
ifeq ($(NOT_RELEASE_BUILD),true)
$(info Not a release build, sleeping for 60 seconds)
$(shell sleep 60)
.DEFAULT_GOAL := noop
.PHONY: noop $(MAKECMDGOALS)
noop $(MAKECMDGOALS):
	@exit 0
endif
endif

IMAGE := $(REGISTRY)/$(IMAGE_NAME):$(IMAGE_TAG)

ifneq ($(NOT_RELEASE_BUILD),true)

build-image: ## Build a linux/amd64 rag-content image tagged $(IMAGE).
	podman build --platform=linux/amd64 -t $(IMAGE) .

# Log in to the registry implied by $(REGISTRY). gcr.io uses the GCS service
# account (GOOGLE_APPLICATION_CREDENTIALS); quay orgs use the robot creds
# injected by the preset-quay-creds Prow preset.
registry-login: ## Log in to the registry selected by $(REGISTRY).
	@case "$(REGISTRY)" in \
		*gcr.io*) \
			echo "Logging in to gcr.io"; \
			docker login -u _json_key --password-stdin https://eu.gcr.io < "$${GOOGLE_APPLICATION_CREDENTIALS}" ;; \
		quay.io/triliovault) \
			echo "Logging in to quay.io/triliovault"; \
			echo "$${QUAY_STABLE_CI_PASSWORD}" | docker login -u "$${QUAY_STABLE_CI_USERNAME}" --password-stdin quay.io ;; \
		quay.io/triliodata) \
			echo "Logging in to quay.io/triliodata"; \
			echo "$${QUAY_STABLE_RELEASE_PASSWORD}" | docker login -u "$${QUAY_STABLE_RELEASE_USERNAME}" --password-stdin quay.io ;; \
		*) echo "No login configured for registry '$(REGISTRY)'" >&2; exit 1 ;; \
	esac

build-docker-image: registry-login
	docker buildx build --push --platform=linux/amd64 -t $(IMAGE) -f Containerfile .
endif

help: ## Show this help screen
	@echo 'Usage: make <OPTIONS> ... <TARGETS>'
	@echo ''
	@echo 'Available targets are:'
	@echo ''
	@grep -E '^[ a-zA-Z0-9_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-25s\033[0m %s\n", $$1, $$2}'
	@echo ''

model-safetensors: ## Download model.safetensors to embeddings_model
	@if [ ! -f embeddings_model/model.safetensors ]; then \
		echo "Downloading model.safetensors..."; \
		wget "https://huggingface.co/sentence-transformers/all-mpnet-base-v2/resolve/9a3225965996d404b775526de6dbfe85d3368642/model.safetensors" -O embeddings_model/model.safetensors; \
	else \
		echo "model.safetensors already exists. Skipping download."; \
	fi
