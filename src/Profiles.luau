--!strict
--- Named parser grammar flag profiles (`upstream`, `studio`, `experimental`) pinned to Luau 0.748.
local CallerError = require("./CallerError")
local Grammar = require("./Grammar")
local Types = require("./Types")
CallerError.registerSource()
local defaults = table.clone(Grammar.defaults) :: { [string]: boolean }
local upstream = table.freeze(table.clone(defaults)) :: Types.ResolvedFlags
local studio = table.clone(defaults)
-- In 0.748, LuauSingleTypeOptionalPackReturnsAttributeParens affects parser output;
-- LuauSolverV2, LuauAllowGlobalDeclarationToBeCalledClass, and DebugLuauReportReturnTypeVariadicWithTypeSuffix mirror enabled upstream Studio flags (no-ops in Parser.cpp).
studio.LuauSolverV2 = true
studio.LuauSingleTypeOptionalPackReturnsAttributeParens = true
studio.LuauAllowGlobalDeclarationToBeCalledClass = true
table.freeze(studio)
local experimental = table.clone(defaults)
for name in experimental do
	experimental[name] = true
end
table.freeze(experimental)
local profiles: { [string]: Types.ResolvedFlags } = table.freeze({
	upstream = upstream,
	studio = studio :: Types.ResolvedFlags,
	experimental = experimental :: Types.ResolvedFlags,
} :: { [string]: Types.ResolvedFlags })
--- Named parser grammar flag profiles (`upstream`, `studio`, `experimental`) pinned to Luau 0.748.
local Profiles = {
	--- Frozen map of built-in parser profiles keyed by name (`"upstream"`, `"studio"`, `"experimental"`).
	named = profiles,
}

--- Resolves a built-in profile name or validates a custom `GrammarFlags` table against upstream defaults.
function Profiles.resolve(value: (string | Types.GrammarFlags)?): Types.ResolvedFlags
	if value == nil then
		return upstream
	end
	if type(value) == "string" then
		local resolved = profiles[value]
		if resolved == nil then
			CallerError.throw("Unknown parser profile: " .. value, 2)
		end
		return resolved
	end
	if type(value) ~= "table" then
		CallerError.throw("profile must be a name or flag table", 2)
	end
	local result = table.clone(defaults)
	for key, flag in value :: { [string]: any } do
		if defaults[key] == nil then
			CallerError.throw("Unknown grammar flag: " .. tostring(key), 2)
		end
		if type(flag) ~= "boolean" then
			CallerError.throw("Grammar flags must be boolean", 2)
		end
		result[key] = flag
	end
	return table.freeze(result) :: Types.ResolvedFlags
end
return table.freeze(Profiles)
