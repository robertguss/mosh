## Mosh Single-File MoDB Schema (`.mosh/state.modb`, v3):
## Unifies sessions, append-only turn events, offloaded blobs, deterministic folios,
## durable queue/steer inbox items, MCP pins, approvals, fold cursors, speculations,
## and scoped sub-agent delegations inside one ACID file, alongside lock-free cancel flags.
module Store.Schema
expose state_file_path,
schema,
schema_v2,
schema_v1,
sessions_table,
turns_table,
turns_by_session_index,
messages_table,
messages_by_session_index,
blobs_table,
blobs_by_session_index,
folios_table,
folios_by_session_index,
inbox_table,
inbox_by_session_index,
mcp_pins_table,
blobs_fts,
code_files_table,
code_symbols_table,
code_symbols_by_file_index,
code_edges_table,
code_edges_by_from_index,
code_edges_by_to_index,
test_links_table,
memory_table,
memory_fts,
symbols_fts,
checkpoints_table,
checkpoints_by_session_index,
world_workspaces_table,
extensions_table,
rlm_queries_table,
approvals_table,
approvals_by_session_index,
approval_grants_table,
approval_grants_by_session_index,
fold_cursors_table,
speculations_table,
speculations_by_session_index,
delegations_table,
delegations_by_parent_index,
cancel_flag_path,
is_cancel_requested?,
set_cancel_flag,
clear_cancel_flag,
open_state,
open_state_ro
use Modb.Fts{FtsIndex}
use Modb.Ledger{Db, LedgerError, Schema}
use Modb.Table{Index, Table}
use Types{
  ApprovalGrantRec,
  CheckpointRec,
  CodeEdgeRec,
  CodeFileRec,
  CodeSymbolRec,
  DelegationRec,
  ExtensionRec,
  FoldCursorRec,
  FolioEntry,
  InboxItem,
  McpServerPin,
  OffloadedBlob,
  PendingApprovalRec,
  RlmSubQueryRec,
  SessionMessageRec,
  SessionMeta,
  SpeculationRec,
  TestLinkRec,
  TurnEvent,
  VerifiedMemoryRec,
  WorldWorkspaceRec
}

state_file_path = ".mosh/state.modb"

fn schema_v1() : Schema
  Ledger.schema(1).with_require_reason(false).with_migration(
    Ledger.migration(1, "initialize mosh schema", fn(tx) Ok(tx) end)
  )
end

fn schema_v2() : Schema
  Ledger.schema(2).with_require_reason(false).with_migration(
    Ledger.migration(1, "initialize mosh schema", fn(tx) Ok(tx) end)
  ).with_migration(
    Ledger.migration(2, "add approvals, fold cursors, and speculations", fn(tx) Ok(tx) end)
  )
end

fn schema() : Schema
  Ledger.schema(3).with_require_reason(false).with_migration(
    Ledger.migration(1, "initialize mosh schema", fn(tx) Ok(tx) end)
  ).with_migration(
    Ledger.migration(2, "add approvals, fold cursors, and speculations", fn(tx) Ok(tx) end)
  ).with_migration(Ledger.migration(3, "add scoped sub-agent delegations", fn(tx) Ok(tx) end))
end

fn sessions_table() : Table(Text, SessionMeta)
  Table.text_key[SessionMeta]("mosh_sessions")
end

fn turns_by_session_index() : Index(Text, TurnEvent, Text)
  Table.text_index[Text, TurnEvent]("mosh_turns_by_session", fn(t) t.session_id end)
end

fn turns_table() : Table(Text, TurnEvent)
  Table.text_key[TurnEvent]("mosh_turns").with_index(turns_by_session_index())
end

fn messages_by_session_index() : Index(Text, SessionMessageRec, Text)
  Table.text_index[Text, SessionMessageRec]("mosh_messages_by_session", fn(m) m.session_id end)
end

fn messages_table() : Table(Text, SessionMessageRec)
  Table.text_key[SessionMessageRec]("mosh_messages").with_index(messages_by_session_index())
end

fn blobs_by_session_index() : Index(Text, OffloadedBlob, Text)
  Table.text_index[Text, OffloadedBlob]("mosh_blobs_by_session", fn(b) b.session_id end)
end

fn blobs_table() : Table(Text, OffloadedBlob)
  Table.text_key[OffloadedBlob]("mosh_blobs").with_index(blobs_by_session_index())
end

fn folios_by_session_index() : Index(Text, FolioEntry, Text)
  Table.text_index[Text, FolioEntry]("mosh_folios_by_session", fn(f) f.session_id end)
end

fn folios_table() : Table(Text, FolioEntry)
  Table.text_key[FolioEntry]("mosh_folios").with_index(folios_by_session_index())
end

fn inbox_by_session_index() : Index(Text, InboxItem, Text)
  Table.text_index[Text, InboxItem]("mosh_inbox_by_session", fn(i) i.session_id end)
end

fn inbox_table() : Table(Text, InboxItem)
  Table.text_key[InboxItem]("mosh_inbox").with_index(inbox_by_session_index())
end

fn mcp_pins_table() : Table(Text, McpServerPin)
  Table.text_key[McpServerPin]("mosh_mcp_pins")
end

fn blobs_fts() : FtsIndex
  Fts.index("mosh_blobs")
end

fn code_files_table() : Table(Text, CodeFileRec)
  Table.text_key[CodeFileRec]("mosh_code_files")
end

fn code_symbols_by_file_index() : Index(Text, CodeSymbolRec, Text)
  Table.text_index[Text, CodeSymbolRec]("mosh_code_symbols_by_file", fn(s) s.file_path end)
end

fn code_symbols_table() : Table(Text, CodeSymbolRec)
  Table.text_key[CodeSymbolRec]("mosh_code_symbols").with_index(code_symbols_by_file_index())
end

fn code_edges_by_from_index() : Index(Text, CodeEdgeRec, Text)
  Table.text_index[Text, CodeEdgeRec]("mosh_code_edges_by_from", fn(e) e.from_symbol end)
end

fn code_edges_by_to_index() : Index(Text, CodeEdgeRec, Text)
  Table.text_index[Text, CodeEdgeRec]("mosh_code_edges_by_to", fn(e) e.to_symbol end)
end

fn code_edges_table() : Table(Text, CodeEdgeRec)
  Table.text_key[CodeEdgeRec]("mosh_code_edges").with_index(code_edges_by_from_index()).with_index(
    code_edges_by_to_index()
  )
end

fn test_links_table() : Table(Text, TestLinkRec)
  Table.text_key[TestLinkRec]("mosh_test_links")
end

fn memory_table() : Table(Text, VerifiedMemoryRec)
  Table.text_key[VerifiedMemoryRec]("mosh_memory")
end

fn memory_fts() : FtsIndex
  Fts.index("mosh_memory")
end

fn symbols_fts() : FtsIndex
  Fts.index("mosh_symbols")
end

fn checkpoints_by_session_index() : Index(Text, CheckpointRec, Text)
  Table.text_index[Text, CheckpointRec]("mosh_checkpoints_by_session", fn(c) c.session_id end)
end

fn checkpoints_table() : Table(Text, CheckpointRec)
  Table.text_key[CheckpointRec]("mosh_checkpoints").with_index(checkpoints_by_session_index())
end

fn world_workspaces_table() : Table(Text, WorldWorkspaceRec)
  Table.text_key[WorldWorkspaceRec]("mosh_world_workspaces")
end

fn extensions_table() : Table(Text, ExtensionRec)
  Table.text_key[ExtensionRec]("mosh_extensions")
end

fn rlm_queries_table() : Table(Text, RlmSubQueryRec)
  Table.text_key[RlmSubQueryRec]("mosh_rlm_queries")
end

fn approvals_by_session_index() : Index(Text, PendingApprovalRec, Text)
  Table.text_index[Text, PendingApprovalRec]("mosh_approvals_by_session", fn(a) a.session_id end)
end

fn approvals_table() : Table(Text, PendingApprovalRec)
  Table.text_key[PendingApprovalRec]("mosh_approvals").with_index(approvals_by_session_index())
end

fn approval_grants_by_session_index() : Index(Text, ApprovalGrantRec, Text)
  Table.text_index[Text, ApprovalGrantRec](
    "mosh_approval_grants_by_session",
    fn(g) g.session_id end
  )
end

fn approval_grants_table() : Table(Text, ApprovalGrantRec)
  Table.text_key[ApprovalGrantRec]("mosh_approval_grants").with_index(
    approval_grants_by_session_index()
  )
end

fn fold_cursors_table() : Table(Text, FoldCursorRec)
  Table.text_key[FoldCursorRec]("mosh_fold_cursors")
end

fn speculations_by_session_index() : Index(Text, SpeculationRec, Text)
  Table.text_index[Text, SpeculationRec]("mosh_speculations_by_session", fn(s) s.session_id end)
end

fn speculations_table() : Table(Text, SpeculationRec)
  Table.text_key[SpeculationRec]("mosh_speculations").with_index(speculations_by_session_index())
end

fn delegations_by_parent_index() : Index(Text, DelegationRec, Text)
  Table.text_index[Text, DelegationRec]("mosh_delegations_by_parent", fn(d) d.parent_session_id end)
end

fn delegations_table() : Table(Text, DelegationRec)
  Table.text_key[DelegationRec]("mosh_delegations").with_index(delegations_by_parent_index())
end

fn sanitize_flag_id(session_id: Text) : Text
  session_id.replace("/", "_").replace("..", "_").replace(" ", "_").trim
end

## Returns workspace-relative lock-free cancellation flag path for `session_id`.
fn cancel_flag_path(session_id: Text) : Text
  clean = sanitize_flag_id(session_id)
  if clean.empty?
    ".mosh/runtime/default.cancel"
  else
    ".mosh/runtime/#{clean}.cancel"
  end
end

fn is_cancel_requested?(files: Files, session_id: Text) : Bool
  files.exists?(cancel_flag_path(session_id))
end

fn set_cancel_flag(files: Files, session_id: Text) : Result(Unit, FileError)
  _mk = files.make_folder(".mosh/runtime")
  files.write_text(cancel_flag_path(session_id), "cancel\n")
end

fn clear_cancel_flag(files: Files, session_id: Text) : Unit
  p = cancel_flag_path(session_id)
  if files.exists?(p)
    _rm = files.remove(p)
  end
  Unit
end

fn open_state(files: Files, path: Text, now: Time) : Result(Db, LedgerError)
  if path.contains?("/")
    parts = path.split("/")
    if parts.size > 1
      folder = parts.take(parts.size - 1).join("/")
      if not folder.empty?
        _res = files.make_folder(folder)
      end
    end
  end
  Ledger.open(files, path, schema(), now)
end

## Opens existing store read-only via `ReadFiles`, tolerating pre-migration v1/v2 databases cleanly.
fn open_state_ro(rf: ReadFiles, path: Text) : Result(Db, LedgerError)
  case Ledger.open_read_only(rf, path, schema())
    Ok(db): Ok(db)
    Error(le):
      if le is Ledger.InvalidMigration(reason: _)
        case Ledger.open_read_only(rf, path, schema_v2())
          Ok(db2): Ok(db2)
          Error(le2):
            if le2 is Ledger.InvalidMigration(reason: _)
              Ledger.open_read_only(rf, path, schema_v1())
            else
              Error(le2)
            end
        end
      else
        Error(le)
      end
  end
end
