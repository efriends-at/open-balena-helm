# openBalena on a local Docker Desktop Kubernetes cluster.
# Every kubectl/helm call pins the context explicitly - never relies on the current one.

KUBE_CONTEXT ?= docker-desktop
NAMESPACE    ?= openbalena

KUBECTL = kubectl --context $(KUBE_CONTEXT) -n $(NAMESPACE)
HELM    = helm --kube-context $(KUBE_CONTEXT) -n $(NAMESPACE)

# Domain: keep the one of an existing install (so an IP change does not silently re-key
# everything), otherwise derive openbalena.<LAN-IP>.nip.io. Override with DNS_TLD=...
LAN_IP        ?= $(shell (ipconfig getifaddr en0 || ipconfig getifaddr en1 || hostname -I 2>/dev/null | awk '{print $$1}') 2>/dev/null | head -n1)
INSTALLED_TLD := $(shell $(HELM) get values openbalena -a -o yaml 2>/dev/null | awk '/^dnsTld:/{print $$2}')
DNS_TLD       ?= $(or $(INSTALLED_TLD),openbalena.$(LAN_IP).nip.io)

# Device types the dashboard's Host OS catalog sync (and the API) cover, e.g.
#   CONTRACT_ALLOWLIST='hw.device-type/generic-amd64;arch.sw/amd64;hw.device-family/generic-x86;hw.device-manufacturer/generic'
# (device types PLUS their arch/family/manufacturer contracts, see README)
# Empty = all device types, but then the sync currently fails on legacy device types
# (open-balena-ui bug, see DEVELOPMENT.md). Kept from the installed release unless overridden.
INSTALLED_ALLOWLIST := $(shell $(HELM) get values openbalena-ui -a -o json 2>/dev/null | python3 -c 'import sys,json; print(json.load(sys.stdin).get("contractAllowlist",""))' 2>/dev/null)
CONTRACT_ALLOWLIST ?= $(INSTALLED_ALLOWLIST)

# must match images.api in openbalena/values.yaml
API_VERSION       ?= v$(shell sed -n 's|^ *api: balena/open-balena-api:\(.*\)|\1|p' openbalena/values.yaml)
UI_VERSION        ?= v0.9.7
POSTGREST_VERSION ?= v0.1.5
BUILD_DIR         ?= .build

SUPERUSER_PASSWORD = $$($(KUBECTL) get secret openbalena-secrets -o jsonpath='{.data.SUPERUSER_PASSWORD}' | base64 -d)

.PHONY: help up install install-ui ui-images edge-up edge-down status showpass ca docker-ca cli-env login uninstall purge

help: ## list targets
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  %-12s %s\n",$$1,$$2}'
	@echo; echo "  domain:    $(DNS_TLD)   (override: make <target> DNS_TLD=...)"
	@echo "  allowlist: $(or $(CONTRACT_ALLOWLIST),<all device types>)   (CONTRACT_ALLOWLIST=...)"

up: install edge-up ui-images install-ui ## everything: core, LAN forwarder, dashboard
	@$(MAKE) --no-print-directory status

install: ## install/upgrade the openBalena core chart
	@test -n "$(LAN_IP)$(INSTALLED_TLD)" || { echo "could not detect LAN IP, pass DNS_TLD=..."; exit 1; }
	$(HELM) upgrade --install openbalena ./openbalena --create-namespace -f values.localdev.yaml --set dnsTld=$(DNS_TLD) \
	  --set-string contractAllowlist='$(CONTRACT_ALLOWLIST)'
	@echo "waiting for pods (first start: CA bootstrap + DB migrations, ~3-5 min)..."
	$(KUBECTL) wait --for=condition=Available deploy --all --timeout=600s

edge-up: ## start the LAN forwarder for ports 80/443/1936 (see edge/compose.yaml)
	docker compose -f edge/compose.yaml up -d

edge-down: ## stop the LAN forwarder
	docker compose -f edge/compose.yaml down

ui-images: ## build the dashboard images locally (upstream images are amd64-only)
	@mkdir -p $(BUILD_DIR)
	@[ -d $(BUILD_DIR)/open-balena-ui ] || git clone -q --depth 1 --branch $(UI_VERSION) https://github.com/efriends-at/open-balena-ui.git $(BUILD_DIR)/open-balena-ui
	@[ -d $(BUILD_DIR)/open-balena-postgrest ] || git clone -q --depth 1 --branch $(POSTGREST_VERSION) https://github.com/ob-community/open-balena-postgrest.git $(BUILD_DIR)/open-balena-postgrest
	docker build -t local/open-balena-ui:$(UI_VERSION:v%=%) --build-arg OPEN_BALENA_UI_VERSION=$(UI_VERSION:v%=%) $(BUILD_DIR)/open-balena-ui
	docker build -t local/open-balena-postgrest:$(POSTGREST_VERSION:v%=%) $(BUILD_DIR)/open-balena-postgrest

install-ui: ## install/upgrade the dashboard chart (same namespace as core)
	$(HELM) upgrade --install openbalena-ui ./openbalena-ui -f values.localdev.yaml --set dnsTld=$(DNS_TLD) --set apiVersion=$(API_VERSION) \
	  --set-string contractAllowlist='$(CONTRACT_ALLOWLIST)'
	$(KUBECTL) rollout status deploy/ui --timeout=180s

status: ## pods and URLs
	@$(KUBECTL) get pods
	@echo; echo "API:       https://api.$(DNS_TLD)"; echo "Dashboard: https://admin.$(DNS_TLD)"

showpass: ## superuser credentials
	@echo "user:     admin@$(DNS_TLD)"
	@echo "password: $(SUPERUSER_PASSWORD)"

ca: ## export the private CA: root-ca.pem (browser/OS trust) and ca-bundle.pem (CLI/docker)
	@$(KUBECTL) exec deploy/api -c api -- cat /certs/ca-bundle.pem > ca-bundle.pem
	@$(KUBECTL) exec deploy/api -c api -- cat /certs/root-ca.pem > root-ca.pem
	@echo "wrote ca-bundle.pem and root-ca.pem"
	@echo "macOS - trust the ROOT CA (not the bundle: only the first cert of a file is imported):"
	@echo "  sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain $(CURDIR)/root-ca.pem"

docker-ca: ca ## let the Docker daemon trust the registry (restart Docker Desktop afterwards)
	mkdir -p $(HOME)/.docker/certs.d/registry2.$(DNS_TLD)
	cp ca-bundle.pem $(HOME)/.docker/certs.d/registry2.$(DNS_TLD)/ca.crt
	@echo "now restart Docker Desktop once so the daemon loads it"

cli-env: ## print env vars for the balena CLI: eval "$$(make cli-env)"
	@echo "export NODE_EXTRA_CA_CERTS=$(CURDIR)/ca-bundle.pem BALENARC_BALENA_URL=$(DNS_TLD)"

login: ca ## log the balena CLI into this openBalena as superuser
	NODE_EXTRA_CA_CERTS=$(CURDIR)/ca-bundle.pem BALENARC_BALENA_URL=$(DNS_TLD) \
	  balena login --credentials --email admin@$(DNS_TLD) --password "$(SUPERUSER_PASSWORD)"

uninstall: ## remove the releases, KEEP data (PVCs + secret are annotated keep)
	-$(HELM) uninstall openbalena-ui
	-$(HELM) uninstall openbalena

purge: uninstall edge-down ## remove everything incl. data (deletes the namespace)
	kubectl --context $(KUBE_CONTEXT) delete namespace $(NAMESPACE) --ignore-not-found
