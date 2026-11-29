## Mosh Local-First `mo serve` Daemon Entrypoint (`v0.4.0`).
module Main
use Daemon.Server
use Daemon.Worker
use Interop.McpServer
use Web.Routes

api
  port 7700
  static "/assets" from "web/frontend/dist/assets"

  get "/health" Server.health
  get "/api/orient" Server.orient
  post "/api/index" Server.run_index
  get "/api/policy" Server.get_policy
  get "/api/diagnostics" Server.workspace_diagnostics
  get "/api/git/status" Server.git_status
  get "/api/git/diff" Server.git_diff
  get "/api/complete" Server.complete_symbols_and_files
  post "/internal/sse" Server.publish_internal_sse
  post "/mcp" McpServer.handle_mcp

  scope "/api/mcp"
    get "/servers" Server.list_mcp_servers
    post "/approve" Server.approve_mcp_server
  end

  scope "/app"
    get "" Routes.sessions_index
    get "/sessions/:id" Routes.session_show
    get "/sessions/:id/sse" Routes.session_sse_feed
    get "/recon" Routes.recon_index
    get "/worlds" Routes.worlds_index
    get "/extensions" Routes.extensions_index
    get "/search" Routes.search_memories
    get "/backup" Routes.export_verified_backup
  end

  scope "/api/sessions"
    get "" Server.list_sessions
    post "" Server.create_session
    post "/:id/config" Server.update_session_config
    get "/:id/checkpoints" Server.list_session_checkpoints
    get "/:id/checkpoints/:cp_id/diff" Server.checkpoint_diff
    post "/:id/undo" Server.undo_session_checkpoint
    post "/:id/cancel" Server.cancel_session_turn
    get "/:id/approvals" Server.list_session_approvals
    post "/:id/approvals/:aid" Worker.decide_and_resume_approval
    post "/:id/fold" Server.fold_session_folio
    get "/:id/cost" Server.session_cost_breakdown
    post "/:id/speculate" Server.create_speculation
    get "/:id/speculations" Server.list_speculations
    get "/:id/events" Server.session_events
    get "/:id/messages" Server.session_messages
    get "/:id/stream" Server.session_stream
    get "/:id/delegations" Server.list_session_delegations
    post "/:id/delegations" Worker.run_session_delegation
    post "/:id/inbox" Server.post_inbox
    post "/:id/run" Worker.run_session_prompt
  end

  scope "/api/worlds"
    get "" Server.list_worlds
    get "/:id/diff" Server.world_diff
    post "/:id/run" Worker.run_speculative_world_turn
    post "/:id/land" Server.land_world
    post "/:id/drop" Server.drop_world
  end

  scope "/api/extensions"
    get "" Server.list_extensions
    post "/propose" Server.propose_extension
    post "/approve" Server.approve_extension
    post "/:id/approve" Server.approve_extension_by_id
    post "/:id/disable" Server.disable_extension_by_id
  end

  job "mosh.worker.drain" Worker.drain_tick every 5.seconds

  status Server.ApiBadRequest(_) = 400
  status Server.ApiUnauthorized(_) = 401
  status Server.ApiNotFound(_) = 404
  status Server.ApiConflict(_) = 409
  status Server.ApiStorageFailed(_) = 500
  status Routes.WebUnauthorized(_) = 401
  status Routes.WebNotFound(_) = 404
  status Routes.WebStorageErr(_) = 500
end
