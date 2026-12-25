-- Tiny zero-dependency test helper for Lua 5.1 (runs on iStoreOS /tmp copies).
local M = { passed = 0, failed = 0 }

local function fmt(v)
	if type(v) == "string" then
		return string.format("%q", v)
	end
	return tostring(v)
end

function M.section(name)
	io.write("\n-- " .. tostring(name) .. " --\n")
end

function M.eq(actual, expected, msg)
	if actual ~= expected then
		M.failed = M.failed + 1
		io.write(string.format("FAIL %s: expected %s, got %s\n", tostring(msg or ""), fmt(expected), fmt(actual)))
	else
		M.passed = M.passed + 1
	end
end

function M.ok(cond, msg)
	if not cond then
		M.failed = M.failed + 1
		io.write(string.format("FAIL %s: condition is false\n", tostring(msg or "")))
	else
		M.passed = M.passed + 1
	end
end

function M.contains(haystack, needle, msg)
	if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
		M.failed = M.failed + 1
		io.write(string.format("FAIL %s: expected %s to contain %s\n", tostring(msg or ""), fmt(haystack), fmt(needle)))
	else
		M.passed = M.passed + 1
	end
end

function M.not_contains(haystack, needle, msg)
	if type(haystack) == "string" and haystack:find(needle, 1, true) then
		M.failed = M.failed + 1
		io.write(string.format("FAIL %s: expected %s NOT to contain %s\n", tostring(msg or ""), fmt(haystack), fmt(needle)))
	else
		M.passed = M.passed + 1
	end
end

function M.match(value, pattern, msg)
	if type(value) ~= "string" or not value:match(pattern) then
		M.failed = M.failed + 1
		io.write(string.format("FAIL %s: %s does not match %s\n", tostring(msg or ""), fmt(value), fmt(pattern)))
	else
		M.passed = M.passed + 1
	end
end

function M.truthy(value, msg)
	if not value then
		M.failed = M.failed + 1
		io.write(string.format("FAIL %s: expected truthy, got %s\n", tostring(msg or ""), fmt(value)))
	else
		M.passed = M.passed + 1
	end
end

function M.finish(name)
	io.write(string.format("\n%s: %d passed, %d failed\n", name, M.passed, M.failed))
	if M.failed > 0 then
		os.exit(1)
	end
	os.exit(0)
end

return M
