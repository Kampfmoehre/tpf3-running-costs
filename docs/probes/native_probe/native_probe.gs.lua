-- TEMPORARY probe (not part of the mod): partial writes to a game script's
-- state through state:get_native() / NativeLuaTable:insert. Remove before upload.
function data()
	return {
		updateScript = {
			fileName = "native_probe.script@update",
		},
	}
end
