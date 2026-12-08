vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = vim.fn.getcwd() .. "/lua/?.lua;" .. vim.fn.getcwd() .. "/lua/?/init.lua;" .. package.path

local platform = require("agent_dashboard.platform")

-- Absolute path detection across Linux, macOS, and Windows.
assert(platform.is_abs("/home/user/repo"))
assert(platform.is_abs("/Users/alice/repo"))
assert(platform.is_abs("C:\\Users\\alice\\repo"))
assert(platform.is_abs("c:/Users/alice/repo"))
assert(platform.is_abs("\\\\server\\share\\repo"))
assert(platform.is_abs("//server/share/repo"))
assert(not platform.is_abs(""))
assert(not platform.is_abs("relative/path"))
assert(not platform.is_abs("./local"))
assert(not platform.is_abs(nil))

-- Path normalization and joining.
assert(platform.normalize_path("/home/user/repo///") == "/home/user/repo")
assert(platform.normalize_path("/") == "/")
assert(platform.normalize_path("c:\\Users\\Alice\\My App\\") == "C:/Users/Alice/My App")
assert(platform.normalize_path("c:\\") == "C:/")
assert(platform.normalize_path("c:") == "C:/")
assert(platform.normalize_path("\\\\fileserver\\share\\repo\\") == "//fileserver/share/repo")
assert(platform.join("C:\\Users\\Alice\\", "repo", "notes\\") == "C:/Users/Alice/repo/notes")
assert(platform.join("\\\\server\\share", "sub", "file.json") == "//server/share/sub/file.json")

-- Cross-OS path equality (case-insensitive on Windows, symlink-aware on Unix/macOS).
assert(platform.same_path("C:\\Users\\Alice\\Repo\\", "c:/users/alice/repo", true))
assert(not platform.same_path("C:\\Users\\Alice\\Repo", "C:\\Users\\Alice\\Other", true))
assert(platform.same_path("/Users/Alice/Repo/", "/Users/Alice/Repo", false))
assert(not platform.same_path("/Users/Alice/Repo", "/Users/alice/repo", false))

local tmp = vim.fn.tempname()
local real_dir = tmp .. "/real"
local link_dir = tmp .. "/link"
vim.fn.mkdir(real_dir, "p")
if vim.uv.fs_symlink(real_dir, link_dir) then
    assert(platform.same_path(real_dir, link_dir), "symlinked paths (e.g. macOS /var -> /private/var) match")
end
vim.fn.delete(tmp, "rf")

-- Project containment across Unix and Windows paths.
assert(platform.path_in_project("/home/user/proj", "/home/user/proj/sub/dir", false))
assert(not platform.path_in_project("/home/user/proj", "/home/user/proj-other", false))
assert(platform.path_in_project("C:\\Users\\Alice\\Proj", "c:/users/alice/proj/nested/dir", true))
assert(platform.path_in_project("C:\\Users\\Alice\\Proj\\", "C:\\Users\\Alice\\Proj", true))
assert(not platform.path_in_project("C:\\Users\\Alice\\Proj", "C:\\Users\\Alice\\Proj2", true))
assert(platform.path_in_project("C:\\", "c:\\work\\repo", true))

-- file:// URI decoding across Linux, macOS, Windows drive letters, and UNC shares.
assert(platform.file_uri_to_path("file:///home/user/My%20Project") == "/home/user/My Project")
assert(platform.file_uri_to_path("file:///Users/alice/repo/") == "/Users/alice/repo")
assert(platform.file_uri_to_path("file:///C:/Users/alice/My%20Project") == "C:/Users/alice/My Project")
assert(platform.file_uri_to_path("file:///c%3A/Users/alice/repo") == "C:/Users/alice/repo")
assert(platform.file_uri_to_path("file:///c%3a/Users/alice/repo/") == "C:/Users/alice/repo")
assert(platform.file_uri_to_path("file://localhost/home/user/repo") == "/home/user/repo")
assert(platform.file_uri_to_path("file://fileserver/share/My%20Repo") == "//fileserver/share/My Repo")
assert(platform.file_uri_to_path("C:\\Users\\alice\\repo") == "C:/Users/alice/repo")
assert(platform.file_uri_to_path("") == nil)

-- Terminal newline and shell quoting differences.
assert(platform.term_newline(false) == "\n")
assert(platform.term_newline(true) == "\r")
assert(platform.command_quote("C:/Users/My Name/report.lua", true) == '"C:\\Users\\My Name\\report.lua"')
local unix_quoted = platform.command_quote("/tmp/my path/report.lua", false)
assert(unix_quoted:find("report.lua", 1, true) and unix_quoted:sub(1, 1) == "'" or unix_quoted:sub(1, 1) == '"')

-- Plugin root resolution and process liveness.
local root = platform.plugin_root()
assert(vim.fn.filereadable(root .. "/lua/agent_dashboard/init.lua") == 1, "resolved plugin root: " .. tostring(root))
assert(platform.process_alive(vim.fn.getpid()) == true)
assert(platform.process_alive(99999999) == false)
assert(platform.process_alive(nil) == true)

print("platform tests passed")
vim.cmd("qa!")
