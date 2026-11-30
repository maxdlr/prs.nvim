.PHONY: test e2e

# Runs every tests/*_spec.lua headlessly. Override plenary's location with PLENARY_DIR.
test:
	nvim --headless --noplugin -u tests/minimal_init.lua \
		-c "PlenaryBustedDirectory tests/ { minimal_init = 'tests/minimal_init.lua', sequential = true }"

# Live run against real GitHub data (needs `gh auth login`). Writes are intercepted,
# never sent: see tests/e2e/run.lua.
e2e:
	nvim --headless --noplugin -u tests/minimal_init.lua -l tests/e2e/run.lua
