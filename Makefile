.PHONY: setup_helm_repos
setup_helm_repos:
	# The repositories codacy/requirements.yaml uses. --force-update: a repository of the same name with another URL
	# (codacy/ci-do 2.8.3 has codacy-stable with a trailing slash) would otherwise stop the target
	helm repo add rustfs https://charts.rustfs.com --force-update
	helm repo add codacy-stable https://charts.codacy.com/stable --force-update
	helm repo add codacy-unstable https://charts.codacy.com/unstable --force-update
	helm repo add codacy-incubator https://charts.codacy.com/incubator --force-update
	helm repo add codacy-external https://charts.codacy.com/external --force-update
	helm repo update

.PHONY: create_version_file
create_version_file:
	@if [ ! -e .version ]; \
	then echo "Creating .version file based on the most recent tag..."; \
	git tag --sort creatordate | grep -E "^([0-9]+\.[0-9]+\.[0-9]+)-RC.*" | tail -n -1 > .version; \
	cat .version; \
	else echo ".version file already exists..."; \
	fi

.PHONY: update_internals_versions
# vNext: the analysis worker is an image only (codacy-worker-sh), not a chart, and no longer shares its version with
# engine, so its tag stays pinned in values.yaml (global.workerManager.workers.config.imageVersion). This target used to
# set it to "sh-<engine's version>", which in vNext names a worker image that doesn't exist. It now checks the pinned
# tag; pass WORKER_VERSION=sh-x.y.z to change it.
update_internals_versions:
ifdef WORKER_VERSION
	scripts/set-value.sh codacy/values.yaml global.workerManager.workers.config.imageVersion "${WORKER_VERSION}"
endif
	@tag=$$(grep -E '^[[:space:]]+imageVersion:' codacy/values.yaml | head -1 | awk '{print $$2}'); \
	echo "Worker image tag: $$tag"; \
	case "$$tag" in sh-[0-9]*) ;; *) echo "global.workerManager.workers.config.imageVersion must be a codacy-worker-sh tag (sh-x.y.z), not '$$tag'"; exit 1 ;; esac

.PHONY: update_docs_versions
update_docs_versions:
	$(eval CODACY_VERSION_NUMBER=$(shell sed -e 's/.*/v&/g' .version || echo "development"))
	@echo "Codacy version: ${CODACY_VERSION_NUMBER}"
	# scripts/set-value.sh changes only the line it sets (ytool -e rewrote the whole file)
	scripts/set-value.sh codacy/values.yaml global.codacy.installation.version "${CODACY_VERSION_NUMBER}"
	# docs.codacy.com has one unversioned Self-hosted section, so product links go to the latest docs.
	scripts/set-value.sh codacy/values.yaml global.codacy.documentation.version latest

.PHONY: helm_dep_up
helm_dep_up:
	helm dependency update codacy/
	ls -l codacy/charts/

.PHONY: update_dependencies
update_dependencies: setup_helm_repos helm_dep_up update_internals_versions update_docs_versions

.PHONY: get_release_notes
get_release_notes:
	# Obtain current and previous chart versions from the chart release branches
	$(eval VERSION_NEW=$(shell git branch --remote --sort version:refname | grep -Eo "release-[0-9]+\.[0-9]+\.[0-9]+$$" | tail -n 1 | cut -d - -f 2))
	$(eval VERSION_OLD=$(shell git branch --remote --sort version:refname | grep -Eo "release-[0-9]+\.[0-9]+\.[0-9]+$$" | tail -n 2 | head -n 1 | cut -d - -f 2))
	if [ -z "${VERSION_NEW}" ] || [ -z "${VERSION_OLD}" ]; then echo "Can't find the current or previous chart version from the release branches."; exit 1; fi
	# Clone codacy/release-notes-tools
	if [ -d release-notes-tools ]; then rm -rf release-notes-tools; fi
	git clone -b sh git@github.com:codacy/release-notes-tools.git
	# Fetch updated codacy/chart tags
	git fetch --all --tags --force
	# Generate release notes and create pull request on codacy/docs
	release-notes-tools/run.sh selfhosted ${VERSION_NEW} ${VERSION_OLD} --push



