local ui = require("prs.ui")

describe("ui.ago", function()
	it("formats relative times", function()
		local now = os.time({ year = 2026, month = 1, day = 10, hour = 12 })
		local function iso(seconds_ago)
			return os.date("!%Y-%m-%dT%H:%M:%SZ", now - seconds_ago)
		end
		assert.equals("just now", ui.ago(iso(10), now))
		assert.equals("5m ago", ui.ago(iso(300), now))
		assert.equals("3h ago", ui.ago(iso(3 * 3600), now))
		assert.equals("2d ago", ui.ago(iso(2 * 86400), now))
	end)
end)
