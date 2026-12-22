.PHONY: help generate generate-local bundle-spec test test-wire lint build check

help:
	@echo "d8ctl — generated Camunda 8 CLI spike"
	@echo "  make generate        Bundle the spec from camunda/camunda (SPEC_REF, default main) + rebuild the catalog"
	@echo "  make generate-local  Rebuild the catalog from the committed external-spec/bundled/"
	@echo "  make test       dub test"
	@echo "  make lint       safer-d-check + D-Scanner"
	@echo "  make build      dub build -b release"
	@echo "  make test-wire  build + wire-level header test (scripts/test-wire.sh)"
	@echo "  make check      test + test-wire + lint"

bundle-spec:
	npm run bundle:spec

generate: bundle-spec generate-local

generate-local:
	# --force: dub only watches generate.d, not the specmodel.d it imports,
	# so a cached scripts/d8ctl-generate would emit a stale catalog.
	dub run -q --single --force scripts/generate.d

test:
	dub test

lint:
	dub run -q "safer-d:check@~>2.0"
	dub run -q dscanner@0.16.0-beta.5 -- --styleCheck --config dscanner.ini source

test-wire:
	dub build -q
	./scripts/test-wire.sh ./d8ctl
	./scripts/test-idempotency.sh ./d8ctl

build:
	dub build -b release

check: test test-wire lint
