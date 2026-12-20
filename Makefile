SHELL := /bin/bash

-include .env
export

PROVIDER          ?= libvirt
VAGRANT_INVENTORY := inventories/vagrant/hosts.yml
VAGRANT_ENV       := .vagrant/vagrant-env.sh

# The Vagrant environment uses a temporary hybrid ML-DSA-44 + Ed25519 test key
# stored in .vagrant/. The production path uses config/user.yml directly.
VAGRANT_TEST_KEY  := $(CURDIR)/.vagrant/test_mldsa44_ed25519
VAGRANT_EXTRA_VARS ?= -e ssh_public_key_path=$(VAGRANT_TEST_KEY).pub

ANSIBLE_PLAYBOOK := ansible-playbook
ANSIBLE_LINT     := ansible-lint
YAMLLINT         := yamllint

# The Vagrant targets use a separate Ansible configuration that disables SSH
# multiplexing, so a ControlPersist master cannot outlive the run and make
# `make vagrant-test` appear to hang. syntax-check and lint do not connect and
# keep the default ansible.cfg.
VAGRANT_ANSIBLE_CONFIG := ansible-vagrant.cfg
vagrant-up vagrant-test vagrant-test-fast test bootstrap baseline verify maintenance \
    security-audit: ANSIBLE_CONFIG := $(VAGRANT_ANSIBLE_CONFIG)

.PHONY: help tools collections check-host vagrant-up vagrant-provision \
        vagrant-ssh vagrant-reload vagrant-status vagrant-destroy vagrant-test vagrant-test-fast \
        bootstrap baseline syntax-check lint test verify maintenance security-audit test-runner clean

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "};{printf "  %-20s %s\n", $$1, $$2}'

tools: ## Install the tools listed in requirements-dev.txt with uv
	@for tool in $$(grep -vE '^[[:space:]]*(#|$$)' requirements-dev.txt); do \
		echo "uv tool install $$tool"; \
		uv tool install "$$tool" || exit 1; \
	done

collections: ## Install the required Ansible collections
	ansible-galaxy collection install -r requirements.yml

check-host: ## Report missing host prerequisites (installs nothing)
	scripts/check-host-prerequisites.sh

vagrant-up: ## Create and provision the Vagrant VM
	scripts/vagrant-up.sh

vagrant-provision: baseline ## Re-run the baseline against the VM

vagrant-ssh: ## Open an SSH session to the VM as the administrative user
	@test -f $(VAGRANT_ENV) || scripts/vagrant-inventory.sh
	set -a; . $(VAGRANT_ENV); set +a; ssh -i "$$BASELINE_VAGRANT_KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=.vagrant/known_hosts -p "$$BASELINE_VAGRANT_PORT" "$$BASELINE_VAGRANT_USER@$$BASELINE_VAGRANT_HOST"

vagrant-reload: ## Reboot the VM and wait for SSH
	VAGRANT_EXPERIMENTAL=none_communicator vagrant reload
	scripts/vagrant-wait.sh

vagrant-status: ## Show VM status
	VAGRANT_EXPERIMENTAL=none_communicator vagrant status

vagrant-destroy: ## Destroy the VM
	scripts/vagrant-destroy.sh

vagrant-test: ## Run the integration test suite against the VM (TEST=test_NAME.sh to focus)
	scripts/vagrant-test.sh $(if $(TEST),"$(TEST)")

vagrant-test-fast: ## Run the baseline smoke tests against the VM
	scripts/vagrant-test.sh --smoke

bootstrap: ## Run playbooks/bootstrap.yml against the Vagrant VM
	@test -f $(VAGRANT_ENV) || scripts/vagrant-inventory.sh
	set -a; . $(VAGRANT_ENV); set +a; $(ANSIBLE_PLAYBOOK) -i $(VAGRANT_INVENTORY) playbooks/bootstrap.yml

baseline: ## Run playbooks/baseline.yml against the Vagrant VM (EXTRA_VARS=...)
	@test -f $(VAGRANT_ENV) || scripts/vagrant-inventory.sh
	set -a; . $(VAGRANT_ENV); set +a; $(ANSIBLE_PLAYBOOK) -i $(VAGRANT_INVENTORY) playbooks/baseline.yml $(VAGRANT_EXTRA_VARS) $(EXTRA_VARS)

syntax-check: ## ansible-playbook --syntax-check on every playbook
	@for p in playbooks/*.yml tests/playbooks/*.yml; do echo "== $$p"; $(ANSIBLE_PLAYBOOK) --syntax-check -i $(VAGRANT_INVENTORY) "$$p" || exit 1; done

lint: ## ansible-lint and yamllint
	$(ANSIBLE_LINT)
	$(YAMLLINT) .

test: ## Run the integration test suite against the Vagrant VM
	scripts/vagrant-test.sh

test-runner: ## Test integration suite failure handling without a VM
	bash tests/unit/test_runner.sh

verify: ## Run playbooks/verify.yml against the Vagrant VM (EXTRA_VARS=...)
	@test -f $(VAGRANT_ENV) || scripts/vagrant-inventory.sh
	set -a; . $(VAGRANT_ENV); set +a; $(ANSIBLE_PLAYBOOK) -i $(VAGRANT_INVENTORY) playbooks/verify.yml $(VAGRANT_EXTRA_VARS) $(EXTRA_VARS)

maintenance: ## Generate the maintenance report
	@test -f $(VAGRANT_ENV) || scripts/vagrant-inventory.sh
	set -a; . $(VAGRANT_ENV); set +a; $(ANSIBLE_PLAYBOOK) -i $(VAGRANT_INVENTORY) playbooks/maintenance.yml $(VAGRANT_EXTRA_VARS)

security-audit: ## Generate the security audit report
	@test -f $(VAGRANT_ENV) || scripts/vagrant-inventory.sh
	set -a; . $(VAGRANT_ENV); set +a; $(ANSIBLE_PLAYBOOK) -i $(VAGRANT_INVENTORY) playbooks/security-audit.yml $(VAGRANT_EXTRA_VARS)

clean: ## Remove generated local state
	rm -f $(VAGRANT_ENV)
