--!strict
-- Dev-check block opener (mirrors the pure harness window).

tern.command({
	id = "open",
	title = "Run dev worktree check",
	run = function(cx)
		cx:new_block("issue-worktree-dev-check.check", {}, "replace")
	end,
})
