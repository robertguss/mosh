## Mosh Local-First `mo serve` Daemon Entrypoint.
module Main
use Daemon.Server
use Daemon.Worker

api
  port 7700

  get "/health" Server.health
  get "/api/orient" Server.orient

  scope "/api/sessions"
    get "" Server.list_sessions
    post "" Server.create_session
    get "/:id/events" Server.session_events
    get "/:id/stream" Server.session_stream
    post "/:id/inbox" Server.post_inbox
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
  status Server.ApiNotFound(_) = 404
  status Server.ApiConflict(_) = 409
  status Server.ApiStorageFailed(_) = 500
end
