## Mosh Local-First `mo serve` Daemon Entrypoint.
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
  post "/internal/sse" Server.publish_internal_sse
  post "/mcp" McpServer.handle_mcp

  scope "/app"
    get "" Routes.sessions_index
    get "/sessions/:id" Routes.session_show
    get "/sessions/:id/sse" Routes.session_sse_feed
    get "/recon" Routes.recon_index
    get "/worlds" Routes.worlds_index
    get "/search" Routes.search_memories
    get "/backup" Routes.export_verified_backup
  end

  scope "/api/sessions"
    get "" Server.list_sessions
    post "" Server.create_session
    post "/:id/config" Server.update_session_config
    get "/:id/checkpoints" Server.list_session_checkpoints
    post "/:id/undo" Server.undo_session_checkpoint
    get "/:id/events" Server.session_events
    get "/:id/messages" Server.session_messages
    get "/:id/stream" Server.session_stream
    post "/:id/inbox" Server.post_inbox
    post "/:id/run" Worker.run_session_prompt
  end

  scope "/api/worlds"
    get "" Server.list_worlds
    post "/:id/land" Server.land_world
    post "/:id/drop" Server.drop_world
  end

  scope "/api/extensions"
    post "/approve" Server.approve_extension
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
