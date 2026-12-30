# Production commands, to run on the server from the cloned repository.
# Linux: needs docker and make. Windows: Docker Desktop, Git for Windows and
# make (winget install ezwinports.make), from any terminal.
ifeq ($(OS),Windows_NT)
# Git's bash, not the WSL one that PowerShell finds first. Short path: no spaces.
SHELL := C:/PROGRA~1/Git/bin/bash.exe
# Stop Git Bash from rewriting container paths such as /etc/caddy.
export MSYS_NO_PATHCONV := 1
else
SHELL := /bin/bash
endif
.SHELLFLAGS := -euo pipefail -c
.ONESHELL:
.DEFAULT_GOAL := help

COMPOSE := docker compose -f docker-compose.prod.yml
IMAGE := demokratsika
s ?=

.PHONY: help setup check-env deploy release rollback up down restart ps logs shell artisan backup restore

help: ## List the commands
	@grep -hE '^[a-z-]+:.*## ' Makefile | awk -F ':.*## ' '{printf "  %-10s %s\n", $$1, $$2}'

setup: ## First install: create .env with generated secrets
	@if [ -e .env ]; then echo ".env already exists, nothing changed."; exit 1; fi
	umask 077
	cat .env.production.example > .env
	sed -i "s|^APP_KEY=.*|APP_KEY=base64:$$(openssl rand -base64 32)|" .env
	sed -i "s|^DB_PASSWORD=.*|DB_PASSWORD=$$(openssl rand -hex 24)|" .env
	echo "Created .env. Set APP_DOMAIN and MAIL_*, then run: make deploy"

check-env:
	@if [ ! -f .env ]; then echo "No .env: run make setup"; exit 1; fi
	if grep -q '^APP_DOMAIN=example.com' .env; then echo "Set APP_DOMAIN in .env"; exit 1; fi

deploy: check-env ## Pull the code, build, back up, migrate, restart
	@git pull --ff-only
	$(MAKE) --no-print-directory release

# IMAGE_FROM=<registry image> pulls a prebuilt image instead of building here.
release: check-env ## Same as deploy, without git pull
	@if [ -n "$(IMAGE_FROM)" ]; then
		docker pull "$(IMAGE_FROM)"
		docker tag "$(IMAGE_FROM)" $(IMAGE):next
	else
		APP_IMAGE=$(IMAGE):next $(COMPOSE) build --pull app
	fi
	$(COMPOSE) up -d --wait pg redis
	$(MAKE) --no-print-directory backup
	APP_IMAGE=$(IMAGE):next $(COMPOSE) run --rm --no-deps app php artisan migrate --force
	# Keep the running version for rollbacks, unless this build is identical.
	id() { docker image inspect -f '{{.Id}}' "$(IMAGE):$$1" 2>/dev/null || true; }
	if [ -n "$$(id latest)" ] && [ "$$(id latest)" != "$$(id next)" ]; then
		docker tag $(IMAGE):latest $(IMAGE):previous
	fi
	docker tag $(IMAGE):next $(IMAGE):latest
	if ! $(COMPOSE) up -d --no-build --remove-orphans --wait; then
		$(COMPOSE) logs --tail=50 app worker
		if [ -n "$$(id previous)" ]; then
			echo "Deploy failed: going back to the previous version."
			$(MAKE) --no-print-directory rollback
		fi
		exit 1
	fi
	$(COMPOSE) exec -T caddy caddy reload --config /etc/caddy/Caddyfile
	# Only this app's old images: other projects may share the machine.
	docker image prune -f --filter label=app=demokratsika
	echo "Deployed."

rollback: ## Run the previous image again (does not revert migrations)
	@docker tag $(IMAGE):previous $(IMAGE):latest
	$(COMPOSE) up -d --no-build --wait

up: check-env ## Start, or apply changes made to .env
	@$(COMPOSE) up -d --no-build --wait

down: ## Stop everything (data is kept)
	@$(COMPOSE) down

restart: ## Restart the app and worker
	@$(COMPOSE) restart app worker

ps: ## Show container status
	@$(COMPOSE) ps

logs: ## Follow logs (one service: make logs s=app)
	@$(COMPOSE) logs -f --tail=100 $(s)

shell: ## Open a shell in the app container
	@$(COMPOSE) exec app sh

artisan: ## Run Artisan: make artisan cmd="migrate:status"
	@$(COMPOSE) exec app php artisan $(cmd)

backup: ## Dump the database to backups/
	@mkdir -p backups
	umask 077
	file="backups/$$(date +%Y%m%d-%H%M%S).dump"
	$(COMPOSE) exec -T pg sh -c 'pg_dump -Fc -U "$$POSTGRES_USER" "$$POSTGRES_DB"' > "$$file.tmp"
	mv "$$file.tmp" "$$file"
	echo "Backup: $$file"

restore: ## Overwrite the database: make restore file=backups/x.dump
	@if [ ! -f "$(file)" ]; then echo "Usage: make restore file=backups/x.dump"; exit 1; fi
	$(COMPOSE) stop app worker
	$(COMPOSE) exec -T pg sh -c 'pg_restore --clean --if-exists --no-owner --single-transaction -U "$$POSTGRES_USER" -d "$$POSTGRES_DB"' < "$(file)"
	$(COMPOSE) up -d --no-build --wait
